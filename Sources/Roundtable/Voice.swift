import AVFoundation
import RoundtableCore
import Speech
import SwiftUI

/// How loud it is right now, from the microphone's thread to the animation.
final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private var past = [Float](repeating: 0, count: 48), hit: Float = 0, when = 0.0

    /// From the microphone, about twenty times a second.
    func hear(_ b: AVAudioPCMBuffer) {
        guard let d = b.floatChannelData?[0], b.frameLength > 0 else { return }
        var sum: Float = 0
        for i in 0..<Int(b.frameLength) { sum += d[i] * d[i] }
        let loud = 20 * log10(max(sqrt(sum / Float(b.frameLength)), 1e-6))
        push(min(1, max(0, (loud + 52) / 40)))
    }
    func push(_ v: Float) { lock.withLock { past.removeFirst(); past.append(v) } }
    /// An agent starts a word.
    func word(_ size: Int) { lock.withLock { hit = min(1, 0.55 + Float(size) * 0.05); when = CACurrentMediaTime() } }
    func clear() { lock.withLock { past = past.map { _ in 0 }; hit = 0 } }

    var bars: [Float] { lock.withLock { past } }
    /// The current word, fading.
    var pulse: Double { lock.withLock { Double(hit) * exp(-(CACurrentMediaTime() - when) / 0.22) } }
}

/// Listens through the microphone. Speech becomes text on this Mac whenever macOS can do that for the user's language.
@MainActor
final class MicEar: Ear {
    private let names: [String]
    private let meter: Meter
    private let audio = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var turn = 0, tries = 0
    /// The microphone isn't touched before the user has allowed it.
    private var tapped = false
    /// Words from before macOS started a new sentence, and the sentence it's on.
    private var kept = "", latest = ""
    private var changed: NSObjectProtocol?

    /// Names it should expect to hear.
    init(names: [String], meter: Meter) { self.names = names; self.meter = meter }

    static var recognizer: SFSpeechRecognizer? { SFSpeechRecognizer(locale: .current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")) }
    static var staysHere: Bool { recognizer?.supportsOnDeviceRecognition ?? false }

    func listen(heard: @escaping (String) -> Void, failed: @escaping (String) -> Void) {
        stop()
        kept = ""; latest = ""; tries = 0
        let mine = turn
        Task {
            guard await Self.mayUseMic() else { if turn == mine { failed("Roundtable isn't allowed to use the microphone. Turn it on in System Settings, Privacy & Security, Microphone.") }; return }
            guard await Self.mayRecognize() else { if turn == mine { failed("Roundtable isn't allowed to recognize speech. Turn it on in System Settings, Privacy & Security, Speech Recognition.") }; return }
            if turn == mine { begin(heard, failed) }
        }
    }

    func stop() {
        turn += 1
        if let c = changed { NotificationCenter.default.removeObserver(c); changed = nil }
        if audio.isRunning { audio.stop() }
        if tapped { audio.inputNode.removeTap(onBus: 0); tapped = false }
        request?.endAudio(); task?.cancel(); request = nil; task = nil
        meter.clear()
    }

    private func begin(_ heard: @escaping (String) -> Void, _ failed: @escaping (String) -> Void) {
        guard let r = Self.recognizer, r.isAvailable else { failed("macOS can't recognize speech right now. Try again in a moment."); return }
        let q = SFSpeechAudioBufferRecognitionRequest()
        q.shouldReportPartialResults = true; q.addsPunctuation = true; q.taskHint = .dictation
        q.requiresOnDeviceRecognition = r.supportsOnDeviceRecognition
        q.contextualStrings = names
        let format = audio.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { failed("No microphone was found."); return }
        Self.tap(audio.inputNode, format, q, meter); tapped = true
        audio.prepare()
        do { try audio.start() } catch { stop(); failed("The microphone couldn't be started. \(error.localizedDescription)"); return }
        request = q
        let mine = turn
        let again = { [weak self] in
            guard let self, self.turn == mine else { return }
            self.kept += self.latest.isEmpty ? "" : self.latest + " "; self.latest = ""
            let kept = self.kept, tries = self.tries
            self.stop(); self.kept = kept; self.tries = tries
            self.begin(heard, failed)
        }
        // Headphones plugged in or taken off.
        changed = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: audio, queue: .main) { _ in MainActor.assumeIsolated { again() } }
        task = Self.recognize(r, q) { [weak self] words, done, error in
            guard let self, self.turn == mine else { return }
            if let words, !words.isEmpty {
                // After a short silence macOS sometimes starts over with only the new words. Keep the old ones.
                if words.count < self.latest.count / 2, !self.latest.lowercased().hasPrefix(words.lowercased().prefix(6)) { self.kept += self.latest + " " }
                self.latest = words; self.tries = 0
                heard(self.kept + words)
            }
            guard done || error != nil else { return }
            if let e = error as NSError?, e.code == 201 || e.localizedDescription.contains("Dictation") { self.stop(); failed("Turn on Dictation in System Settings, Keyboard, so macOS can recognize speech."); return }
            // It gives up after a while of silence. Start again, but not forever.
            self.tries += 1
            if self.tries > 8 { self.stop(); failed("Listening stopped. \(error?.localizedDescription ?? "")") } else { again() }
        }
    }

    // These hand back to the main thread themselves, because macOS calls them from its own.
    private nonisolated static func tap(_ node: AVAudioInputNode, _ format: AVAudioFormat, _ q: SFSpeechAudioBufferRecognitionRequest, _ meter: Meter) {
        node.installTap(onBus: 0, bufferSize: 2048, format: format) { b, _ in q.append(b); meter.hear(b) }
    }
    private nonisolated static func recognize(_ r: SFSpeechRecognizer, _ q: SFSpeechAudioBufferRecognitionRequest, _ got: @escaping @MainActor (String?, Bool, Error?) -> Void) -> SFSpeechRecognitionTask {
        r.recognitionTask(with: q) { result, error in
            let words = result?.bestTranscription.formattedString, done = result?.isFinal ?? false
            Task { @MainActor in got(words, done, error) }
        }
    }
    private nonisolated static func mayUseMic() async -> Bool { await AVCaptureDevice.requestAccess(for: .audio) }
    private nonisolated static func mayRecognize() async -> Bool {
        await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) } }
    }
}

/// Which of the Mac's voices each agent has. The user's picks are kept by agent name, so Nova sounds the same in every chat.
enum Voices {
    private static let key = "voices"
    /// The ones worth listening to: no joke voices or old robotic ones.
    static let all: [AVSpeechSynthesisVoice] = {
        let mine = String(AVSpeechSynthesisVoice.currentLanguageCode().prefix(2))
        func good(_ l: String) -> [AVSpeechSynthesisVoice] {
            var seen = Set<String>()
            return AVSpeechSynthesisVoice.speechVoices().filter { v in
                v.language.hasPrefix(l) && !v.voiceTraits.contains(.isNoveltyVoice) && !v.identifier.contains("eloquence") && !v.identifier.contains("speech.synthesis.voice")
            }
            .sorted { ($0.quality.rawValue, $1.name) > ($1.quality.rawValue, $0.name) }
            // Some come in two sizes; the better one is first.
            .filter { seen.insert($0.name + $0.language).inserted }
        }
        let own = good(mine)
        return own.isEmpty ? good("en") : own
    }()

    static func voice(for a: Agent, in team: [Agent]) -> AVSpeechSynthesisVoice? {
        let picked = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        if let id = picked[a.name], let v = AVSpeechSynthesisVoice(identifier: id) { return v }
        // Everyone else gets one nobody in this chat has.
        let taken = Set(team.compactMap { picked[$0.name] })
        let free = all.filter { !taken.contains($0.identifier) }, pool = free.isEmpty ? all : free
        guard let i = team.filter({ picked[$0.name] == nil }).firstIndex(where: { $0.id == a.id }), !pool.isEmpty else { return all.first }
        return pool[i % pool.count]
    }

    static func pick(_ v: AVSpeechSynthesisVoice, for a: Agent) {
        var p = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        p[a.name] = v.identifier; UserDefaults.standard.set(p, forKey: key)
    }

    static func label(_ v: AVSpeechSynthesisVoice) -> String {
        let place = Locale.current.localizedString(forRegionCode: String(v.language.suffix(2))) ?? v.language
        return "\(v.name), \(place)" + (v.quality == .default ? "" : ", natural")
    }
}

/// Reads agents' messages with the Mac's own voices.
@MainActor
final class VoiceMouth: NSObject, ObservableObject, Mouth, AVSpeechSynthesizerDelegate {
    /// How much of the message has been said, in characters.
    @Published private(set) var spoken = 0
    private let meter: Meter
    private let synth = AVSpeechSynthesizer()
    private var done: (() -> Void)?
    private var current: ObjectIdentifier?
    private var guardian: Task<Void, Never>?
    private let team: () -> [Agent]

    init(meter: Meter, team: @escaping () -> [Agent]) { self.meter = meter; self.team = team; super.init(); synth.delegate = self }

    func say(_ text: String, as agent: Agent, done: @escaping () -> Void) { say(text, Voices.voice(for: agent, in: team()), done) }

    func say(_ text: String, _ voice: AVSpeechSynthesisVoice?, _ done: @escaping () -> Void) {
        stop()
        let u = AVSpeechUtterance(string: text)
        u.voice = voice
        self.done = done; current = ObjectIdentifier(u); spoken = 0
        synth.speak(u)
        // If macOS never says it's finished, the conversation still goes on.
        let limit = 15 + Double(text.count) / 6
        guardian = Task { try? await Task.sleep(for: .seconds(limit)); if !Task.isCancelled { let d = self.done; self.stop(); d?() } }
    }

    func stop() {
        guardian?.cancel(); guardian = nil; done = nil; current = nil
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, willSpeakRangeOfSpeechString r: NSRange, utterance u: AVSpeechUtterance) {
        let id = ObjectIdentifier(u)
        Task { @MainActor in
            guard self.current == id else { return }
            self.meter.word(r.length); self.spoken = r.location + r.length
        }
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        let id = ObjectIdentifier(u)
        Task { @MainActor in
            guard self.current == id else { return }
            let d = self.done; self.guardian?.cancel(); self.done = nil; self.current = nil; d?()
        }
    }
}

/// Everything one spoken chat needs.
@MainActor
final class Conversation {
    let meter = Meter(), mouth: VoiceMouth, talk: Talk
    init(engine: RoomEngine, mode: SendMode, whisper: [UUID]) {
        mouth = VoiceMouth(meter: meter) { engine.room.agents }
        talk = Talk(engine: engine, ear: MicEar(names: engine.room.agents.map(\.name), meter: meter), mouth: mouth, mode: mode)
        talk.whisper = whisper
    }
}

/// Takes the place of the message box while the user talks with the team.
struct TalkBar: View {
    @ObservedObject var talk: Talk
    @ObservedObject var mouth: VoiceMouth
    let meter: Meter
    let engine: RoomEngine
    let compact: Bool
    let end: () -> Void
    @State private var sample: VoiceMouth?
    @Environment(\.accessibilityReduceMotion) private var still

    private var speaker: UUID? { if case .speaking(let id) = talk.state { return id }; return nil }
    private var whispering: String? { talk.whisper.isEmpty ? nil : talk.whisper.compactMap { engine.room.agent($0)?.name }.formatted(.list(type: .and)) }

    private var title: String {
        switch talk.state {
        case .listening: return talk.heard.isEmpty ? "Listening" : "You"
        case .thinking: return engine.status ?? "Thinking"
        case .speaking(let id): return engine.room.agent(id)?.name ?? ""
        case .paused: return "Microphone off"
        case .problem: return "Can't listen"
        }
    }
    private var text: AttributedString {
        switch talk.state {
        case .listening:
            if !talk.heard.isEmpty { return AttributedString(talk.heard) }
            return AttributedString(talk.hint ?? whispering.map { "Only \($0) will hear you. Say \u{201C}back to everyone\u{201D} to end the private chat." } ?? "Say something. Start with a name to ask just one person.")
        case .thinking: return AttributedString("They'll answer out loud.")
        case .speaking:
            // Words light up as they're said.
            let all = talk.line as NSString, n = min(mouth.spoken, all.length)
            var said = AttributedString(all.substring(to: n)), rest = AttributedString(all.substring(from: n))
            said.foregroundColor = .primary; rest.foregroundColor = .secondary
            return said + rest
        case .paused: return AttributedString("Turn it on when you want to talk.")
        case .problem(let why): return AttributedString(why)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 16) {
                if !compact { TalkingPeople(agents: engine.room.agents, speaker: speaker, thinking: talk.state == .thinking, whisper: talk.whisper, meter: meter, still: still) }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        if whispering != nil { Image(systemName: "lock.fill").font(.system(size: 10)).accessibilityLabel("Private") }
                        Text(title).font(.system(size: 12.5, weight: .semibold)).contentTransition(.opacity)
                    }
                    .foregroundStyle(speaker.flatMap { engine.room.agent($0)?.color } ?? (isProblem ? Color.attention : .primary))
                    Text(text).font(.system(size: 14)).foregroundStyle(talk.heard.isEmpty && speaker == nil ? .secondary : .primary)
                        .lineLimit(4).truncationMode(.head).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
                .accessibilityElement(children: .combine)
                if talk.state == .listening { VoiceBars(meter: meter, still: still).frame(width: compact ? 54 : 96, height: 34).transition(.scale(scale: 0.6, anchor: .trailing).combined(with: .opacity)) }
            }
            HStack(spacing: 10) {
                Button(action: talk.toggle) { Text(action) }.keyboardShortcut(.space, modifiers: []).help("Space bar")
                if talk.state == .listening, !talk.heard.isEmpty { Button("Send Now") { talk.sendNow() }.keyboardShortcut(.defaultAction) }
                if !compact { voices }
                Spacer(minLength: 0)
                Picker("With", selection: Binding(get: { talk.whisper }, set: { talk.whisper = $0 })) {
                    Text("Everyone").tag([UUID]())
                    ForEach(engine.room.agents) { a in Label("\(a.name), in private", systemImage: "lock.fill").tag([a.id]) }
                    if talk.whisper.count > 1 { Label("\(whispering ?? ""), in private", systemImage: "lock.fill").tag(talk.whisper) }
                }
                .labelsHidden().fixedSize().help("Who hears you")
                if talk.whisper.isEmpty, !compact {
                    Picker("Mode", selection: $talk.mode) { ForEach(SendMode.allCases) { Text($0.rawValue).tag($0) } }.labelsHidden().fixedSize()
                        .help("Debate: they argue it out loud and write a plan. Quick chat: one reply each.")
                }
                Button("End", action: end).keyboardShortcut(.cancelAction).help("Go back to typing")
            }
        }
        .padding(16)
        .background(Color.bubble, in: RoundedRectangle(cornerRadius: 17))
        .animation(still ? nil : .spring(duration: 0.35, bounce: 0.15), value: talk.state)
        .onDisappear { sample?.stop() }
    }

    private var isProblem: Bool { if case .problem = talk.state { return true }; return false }
    private var action: String {
        switch talk.state {
        case .listening: return "Mic Off"
        case .speaking, .thinking: return "Interrupt"
        case .paused: return "Talk"
        case .problem: return "Try Again"
        }
    }

    private var voices: some View {
        Menu("Voices") {
            ForEach(engine.room.agents) { a in
                Menu(a.name) {
                    let now = Voices.voice(for: a, in: engine.room.agents)?.identifier
                    ForEach(Voices.all, id: \.identifier) { v in
                        Toggle(Voices.label(v), isOn: Binding(get: { now == v.identifier }, set: { _ in choose(v, a) }))
                    }
                }
            }
            Divider()
            Button("Get Better Voices…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent")!) }
        }
        .fixedSize()
    }

    /// Lets the user hear a voice when they pick it, unless someone is already talking.
    private func choose(_ v: AVSpeechSynthesisVoice, _ a: Agent) {
        Voices.pick(v, for: a)
        guard speaker == nil else { return }
        if talk.state == .listening { talk.toggle() }
        if sample == nil { sample = VoiceMouth(meter: Meter(), team: { [] }) }
        sample?.say("Hi, I'm \(a.name). This is how I sound.", v) {}
    }
}

/// The team while they talk: whoever has the floor swells with each word and sends out rings, and a wave runs through them while they think.
struct TalkingPeople: View {
    let agents: [Agent], speaker: UUID?, thinking: Bool, whisper: [UUID], meter: Meter, still: Bool

    var body: some View {
        // Only runs while there's something to move.
        TimelineView(.animation(minimumInterval: 1 / 40, paused: still || (speaker == nil && !thinking))) { t in
            let now = t.date.timeIntervalSinceReferenceDate, pulse = still || speaker == nil ? 0 : meter.pulse
            HStack(spacing: 12) {
                ForEach(Array(agents.enumerated()), id: \.element.id) { i, a in
                    let on = speaker == a.id, here = whisper.isEmpty || whisper.contains(a.id)
                    let wave = thinking && here && !still ? max(0, sin(now * 5 - Double(i) * 0.75)) : 0
                    Avatar(name: a.name, color: a.color, size: 40)
                        .background { if on { rings(now, a.color, pulse) } }
                        .scaleEffect(on ? 1.04 + pulse * 0.12 : 1)
                        .offset(y: -5 * wave)
                        .opacity(!here ? 0.2 : speaker == nil || on ? 1 : 0.4)
                        .saturation(here ? 1 : 0.2)
                        .zIndex(on ? 1 : 0)
                }
            }
        }
        .padding(.horizontal, 3)
        .animation(still ? nil : .easeOut(duration: 0.25), value: speaker)
        .animation(still ? nil : .easeOut(duration: 0.25), value: whisper)
        .accessibilityHidden(true)
    }

    private func rings(_ now: Double, _ color: Color, _ pulse: Double) -> some View {
        ZStack {
            Circle().stroke(color, lineWidth: 2).scaleEffect(1.16)
            if !still {
                ForEach(0..<2, id: \.self) { k in
                    let p = (now / 1.5 + Double(k) / 2).truncatingRemainder(dividingBy: 1)
                    Circle().stroke(color, lineWidth: 1.5).scaleEffect(1.16 + p * 0.5).opacity((1 - p) * (0.25 + pulse * 0.6))
                }
            }
        }
    }
}

/// The user's voice, moving across like a recording.
struct VoiceBars: View {
    let meter: Meter, still: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: still)) { t in
            Canvas { c, size in
                let step: CGFloat = 5, n = Int(size.width / step), all = Array(meter.bars.suffix(n)), now = t.date.timeIntervalSinceReferenceDate
                for (i, v) in all.enumerated() {
                    // A slow ripple while it's quiet shows that it's listening.
                    let idle = still ? 0 : 0.05 * (1 + sin(now * 3 - Double(i) * 0.45))
                    let h = max(3, size.height * CGFloat(max(Double(v), idle)))
                    let r = CGRect(x: CGFloat(i) * step + 1, y: (size.height - h) / 2, width: 3, height: h)
                    c.fill(Path(roundedRect: r, cornerRadius: 1.5), with: .color(.mine.opacity(0.35 + 0.65 * Double(i) / Double(max(1, n - 1)))))
                }
            }
        }
        .accessibilityHidden(true)
    }
}
