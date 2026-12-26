import Combine
import Foundation

/// Turns speech into words. `heard` gets everything said since listening started, again each time there's more.
@MainActor public protocol Ear: AnyObject {
    func listen(heard: @escaping (String) -> Void, failed: @escaping (String) -> Void)
    func stop()
}

/// Says something in an agent's voice, then calls `done`, unless it was stopped.
@MainActor public protocol Mouth: AnyObject {
    func say(_ text: String, as agent: Agent, done: @escaping () -> Void)
    func stop()
}

/// A spoken conversation in one chat: listens, sends what the user said, and reads the answers out one at a time.
/// The microphone is never on while an agent is speaking, so they don't end up listening to themselves.
@MainActor
public final class Talk: ObservableObject {
    public enum State: Equatable {
        case listening, thinking, speaking(UUID)
        /// The microphone is off until the user turns it back on.
        case paused
        case problem(String)
    }
    @Published public private(set) var state: State = .paused
    @Published public private(set) var heard = ""
    /// What's being said right now.
    @Published public private(set) var line = ""
    /// Shown while listening, when something needs saying differently.
    @Published public private(set) var hint: String?
    @Published public var mode: SendMode
    /// Who the user is talking with in private. Empty means the whole team.
    @Published public var whisper: [UUID] = []

    private let engine: RoomEngine, ear: Ear, mouth: Mouth
    private var queue: [(who: Agent, text: String)] = []
    private var read = 0
    private var askedFor = Set<UUID>()
    private var watching: Set<AnyCancellable> = []
    private var clock: Task<Void, Never>?
    private var over = true
    /// The user turned the microphone off. Only they turn it back on.
    private var muted = false
    /// Goes up whenever listening starts or stops, so a late word from before is ignored.
    private var turn = 0

    /// How long a silence ends a message, how long to wait for a first word, and the breath between voices.
    private let pause: Double, patience: Double, breath: Double

    public init(engine: RoomEngine, ear: Ear, mouth: Mouth, mode: SendMode = .chat, pause: Double = 1.5, patience: Double = 45, breath: Double = 0.35) {
        self.engine = engine; self.ear = ear; self.mouth = mouth; self.mode = mode
        self.pause = pause; self.patience = patience; self.breath = breath
    }

    public func start() {
        guard over else { return }
        over = false
        read = engine.room.messages.count; askedFor = Set(engine.approvals.map(\.id))
        engine.aloud = true
        // Looked at a moment later, once the engine has finished changing.
        engine.objectWillChange.sink { [weak self] _ in Task { @MainActor in self?.look() } }.store(in: &watching)
        next()
    }

    public func end() {
        guard !over else { return }
        over = true; watching = []; engine.aloud = false
        quiet(); mouth.stop(); queue = []; line = ""; state = .paused
    }

    /// Cuts whoever is speaking short and listens. What they said is still in the chat.
    public func interrupt() {
        guard !over else { return }
        mouth.stop(); queue = []; line = ""; read = engine.room.messages.count
        listen()
    }

    /// Turns the microphone off, or back on.
    public func toggle() {
        guard !over else { return }
        switch state {
        case .listening: quiet(); muted = true; state = .paused; if !queue.isEmpty || engine.isWorking { next() }
        case .speaking, .thinking: interrupt()
        case .paused, .problem: listen()
        }
    }

    /// Sends what's been heard without waiting for a silence.
    public func sendNow() { if state == .listening { finish() } }

    // MARK: The loop

    private func next() {
        guard !over else { return }
        if !queue.isEmpty {
            quiet()
            let (who, text) = queue.removeFirst()
            state = .speaking(who.id); line = text
            mouth.say(text, as: who) { [weak self] in
                guard let self, !self.over, self.state == .speaking(who.id) else { return }
                self.line = ""
                self.after(self.breath) { self.next() }
            }
        } else if engine.isWorking { quiet(); state = .thinking } else if muted { quiet(); state = .paused } else { listen() }
    }

    private func listen() {
        quiet(); muted = false
        turn += 1
        let mine = turn
        heard = ""; state = .listening
        after(patience) { [weak self] in self?.nobody() }
        ear.listen { [weak self] words in
            guard let self, self.turn == mine, self.state == .listening, words != self.heard else { return }
            self.heard = words
            self.after(self.pause) { [weak self] in self?.finish() }
        } failed: { [weak self] why in
            guard let self, self.turn == mine, !self.over else { return }
            self.quiet(); self.state = .problem(why)
        }
    }

    /// Nobody spoke for a while: the team goes on if it can, otherwise the microphone goes off.
    private func nobody() {
        quiet()
        if !queue.isEmpty || engine.isWorking { next() } else { state = .paused }
    }

    private func finish() {
        let words = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        // What came in while they were talking is on screen; the answer to them comes first.
        quiet(); heard = ""; queue = []
        var say = words
        switch Whisper.read(words, engine.room.agents, spoken: true) {
        case .none: break
        case .to(let ids, let rest): whisper = ids; say = rest
        case .leave(let rest): whisper = []; say = rest
        case .unclear: hint = "Say who, like \u{201C}private chat with \(engine.room.agents[0].name)\u{201D}. Nothing was sent."; listen(); return
        }
        hint = nil
        // "Private chat with Rex" on its own just switches over.
        guard say.contains(where: { $0.isLetter || $0.isNumber }) else { listen(); return }
        state = .thinking
        if whisper.isEmpty { engine.send(Self.addressed(say, engine.room.agents), mode: mode) } else { engine.send(say, only: whisper, mode: .chat) }
        // Their own words aren't news.
        read = max(read, engine.room.messages.count)
        look()
    }

    /// Microphone off, timers off.
    private func quiet() { turn += 1; clock?.cancel(); clock = nil; ear.stop() }

    private func after(_ s: Double, _ f: @escaping () -> Void) {
        clock?.cancel()
        clock = Task { try? await Task.sleep(for: .seconds(s)); if !Task.isCancelled { f() } }
    }

    /// Picks up anything new in the chat.
    private func look() {
        guard !over else { return }
        let room = engine.room
        for m in room.messages.dropFirst(read) {
            switch m.kind {
            case .agent:
                if let a = room.agent(m.agentID) { let t = Self.spoken(m.text); if !t.isEmpty { queue.append((a, t)) } }
            case .plan: queue.append((room.agent(m.agentID) ?? room.lead, "I've written the plan. Have a look at it on screen. If you like it, press the button. If not, tell me what to change."))
            case .error: queue.append((room.lead, "Something went wrong. It's on screen."))
            case .notice where m.text == RoomEngine.finished: queue.append((room.lead, "That's everything done."))
            case .notice, .user: break
            }
        }
        read = room.messages.count
        // Yes and no stay on screen: a misheard word must never run something.
        for a in engine.approvals where !askedFor.contains(a.id) {
            askedFor.insert(a.id)
            if let who = room.agent(a.agentID) { queue.append((who, "I need your OK for something. It's on screen.")) }
        }
        switch state {
        case .thinking: next()
        // The user has the floor, unless they haven't said anything yet.
        case .listening where heard.isEmpty && !queue.isEmpty: after(3) { [weak self] in self?.nobody() }
        case .paused where !queue.isEmpty || engine.isWorking: next()
        default: break
        }
    }

    // MARK: Words

    /// "Rex, what do you think?" is for Rex, the way "@Rex" is when typing.
    public static func addressed(_ s: String, _ agents: [Agent]) -> String {
        for a in agents {
            let n = NSRegularExpression.escapedPattern(for: a.name)
            if let r = s.range(of: "^(?:(?:hey|hi|ok|okay|so|and|hello)[, ]+)?\(n)\\b", options: [.regularExpression, .caseInsensitive]),
               let name = s.range(of: a.name, options: .caseInsensitive, range: r) {
                return s.replacingCharacters(in: name, with: "@" + a.name)
            }
        }
        return s
    }

    /// A message the way someone would say it: no marks, code or addresses.
    public static func spoken(_ text: String) -> String {
        var out: [String] = [], code = false, skipped = false
        for raw in text.components(separatedBy: "\n") {
            var l = raw.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("```") { code.toggle(); skipped = true; continue }
            if code || l.hasPrefix("|") || l.range(of: "^[-*_ ]{3,}$", options: .regularExpression) != nil { if !l.isEmpty, l.hasPrefix("|") { skipped = true }; continue }
            l = l.replacing(#/^(#+|>|[-*•]|\d+[.)])\s+/#, with: "")
            l = l.replacing(#/!?\[([^\]]*)\]\([^)]*\)/#) { String($0.1) }
            l = l.replacing(#/https?://\S+/#, with: "a link")
            l = l.replacingOccurrences(of: "(?<![\\w.])@(?=\\w)", with: "", options: .regularExpression)
            l = l.replacing(#/[*`~]+/#, with: "").replacingOccurrences(of: "(?<!\\w)_+|_+(?!\\w)", with: "", options: .regularExpression)
            l = String(l.unicodeScalars.filter { !($0.properties.isEmojiPresentation || $0.value == 0xFE0F || $0.value == 0x200D) }).trimmingCharacters(in: .whitespaces)
            guard !l.isEmpty else { continue }
            if let c = l.last, !".!?:;,…".contains(c) { l += "." }
            out.append(l)
        }
        var t = out.joined(separator: " ")
        // Nobody wants a page read to them.
        if t.count > 700 {
            let head = t.prefix(700)
            let cut = head.lastIndex { ".!?".contains($0) }.map { head[...$0] } ?? head
            t = cut + " The rest is on screen."
        } else if skipped { t += (t.isEmpty ? "" : " ") + "There's more on screen." }
        return t
    }
}
