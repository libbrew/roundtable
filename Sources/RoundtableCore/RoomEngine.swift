import CryptoKit
import Foundation

public struct LiveMessage {
    public var agentID: UUID
    public var text = ""
    public var activity: [String] = []
    public var status: String?
}

public struct PendingApproval: Identifiable {
    public let id = UUID()
    public let agentID: UUID
    public let request: ToolRequest
    let reply: CheckedContinuation<Bool, Never>
}

public enum SendMode: String, CaseIterable, Identifiable {
    case debate = "Debate", chat = "Quick chat"
    public var id: String { rawValue }
}

/// Things worth telling someone who isn't looking.
public enum RoomEvent: Equatable {
    /// A debate or build began, so there will be something to tell.
    case started
    case needsOK(String), planReady, finished, replied, failed
}

/// Runs one group chat: who speaks when, what they've seen, and the move from debate to plan to build to review.
@MainActor
public final class RoomEngine: ObservableObject, Identifiable {
    public nonisolated let id: UUID
    @Published public private(set) var room: Room
    @Published public private(set) var live: LiveMessage?
    @Published public private(set) var approvals: [PendingApproval] = []
    /// Where the current debate is. Nil when nobody is debating.
    @Published public private(set) var round: (now: Int, of: Int)?

    /// Who speaks after the current agent in a quick chat, where the order is known.
    @Published public private(set) var upNext: Agent?

    public nonisolated static let finished = "Build finished"

    public var onEvent: (RoomEvent) -> Void = { _ in }
    /// True while the user is talking with the team instead of typing.
    public var aloud = false

    private var work: Task<Void, Never>?
    /// Who can see what's being said right now, during a private exchange.
    private var whisper: [UUID]?
    /// Messages that have to wait: private ones while the team is busy, and ones for the group during a private exchange.
    private var later: [(id: UUID, only: [UUID]?, mode: SendMode, text: String)] = []
    /// Keeps the Mac from dozing off or slowing the app down while the team works.
    private var awake: NSObjectProtocol?
    private var interrupted = false
    private var deleted = false
    private let makeCLI: () -> ClaudeCLI?
    private let other: (AIChoice) -> OtherAI?
    private let hub: ConnectorHub?
    /// Agents whose model turned out to have no tools, so they can talk but not build.
    private var talkOnly: Set<UUID> = []
    /// Agents whose AI stopped answering during the current run.
    private var away: Set<UUID> = []
    private let save: (Room) -> Void
    /// Where this chat's photos and videos are kept.
    public nonisolated let filesFolder: URL
    /// How the project looked when the latest build began.
    public nonisolated var snapshotFile: URL { filesFolder.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("snapshots/\(id).json") }
    private let memory: TeamMemory
    private let known: () -> [String]
    private var toolsNow: String?

    public init(room: Room, files: URL, memory: TeamMemory, known: @escaping () -> [String], makeCLI: @escaping () -> ClaudeCLI?, other: @escaping (AIChoice) -> OtherAI? = { _ in nil }, hub: ConnectorHub? = nil, save: @escaping (Room) -> Void) {
        id = room.id
        self.room = room
        filesFolder = files
        self.memory = memory
        self.known = known
        self.makeCLI = makeCLI
        self.other = other
        self.hub = hub
        self.save = save
        // The app may have quit mid-run; nothing is running now.
        if self.room.phase.isWorking { self.room.phase = self.room.phase == .building || self.room.phase == .reviewing ? .awaitingApproval : .idle }
    }

    public var isWorking: Bool { work != nil }
    /// False for a waiting message whose turn was called off, by Stop or by quitting.
    public func willAnswer(_ m: ChatMessage) -> Bool { later.contains { $0.id == m.id } }

    // MARK: What the user can do

    public func send(_ raw: String, attachments: [Attachment] = [], guest: String? = nil, only: [UUID]? = nil, mode: SendMode) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines), only = only
        if only == nil {
            // Checked here as well, so nothing meant to be private reaches the group by another way in.
            switch Whisper.read(text, room.agents) {
            case .none: break
            case .to(let ids, let rest): only = ids; text = rest
            case .leave(let rest): text = rest
            case .unclear: return
            }
        }
        // Everyone can open the chat's photo folder, so photos can't be private.
        if only != nil, !attachments.isEmpty { return }
        guard !text.isEmpty || !attachments.isEmpty else { return }
        var m = ChatMessage(kind: .user, text: text, attachments: attachments.isEmpty ? nil : attachments)
        m.guest = guest; m.only = only
        if isWorking, only != nil || whisper != nil {
            m.waiting = true; post(m); later.append((m.id, only, mode, text)); return
        }
        post(m)
        if isWorking { interrupted = true; return }
        answer(only, mode, text)
    }

    private func answer(_ only: [UUID]?, _ mode: SendMode, _ text: String) {
        if let only {
            let who = room.agents.filter { only.contains($0.id) }
            guard !who.isEmpty else { return }
            // Set right away, so anything sent from here on knows a private chat is going on.
            whisper = who.map(\.id)
            start { try await self.privately(who) }
            return
        }
        // "@Rex what do you think?" goes to Rex alone in quick chat.
        let named = named(in: text)
        if mode == .debate { onEvent(.started) }
        start { mode == .debate ? try await self.debate() : try await self.chat(named.isEmpty ? self.room.agents : named) }
    }

    /// The people an @mention calls on.
    public func named(in text: String) -> [Agent] { room.agents.filter { Parse.mentions($0.name, in: text) } }

    public func buildPlan() {
        guard !isWorking, room.phase == .awaitingApproval else { return }
        // A build that stopped partway and is tried again still goes back to before the first try.
        let again = room.buildStart != nil && room.backup.map { !$0.complete && !$0.undone } == true && copies.has(.before)
        room.buildStart = room.messages.count
        post(ChatMessage(kind: .user, text: room.way == .work ? "Looks good. Go ahead." : "Looks good. Build it."))
        let (folder, file, copies) = (room.folder, snapshotFile, copies)
        onEvent(.started)
        start {
            if !again {
                let problem = await Task.detached { () -> String? in
                    ProjectFiles.snapshot(folder, to: file)
                    do { try copies.save(.before, limited: true); return nil } catch { return error.localizedDescription }
                }.value
                self.room.backup = problem == nil ? Backup() : nil
                if let problem { self.post(ChatMessage(kind: .notice, text: "This build can't be undone. \(problem)")) }
            }
            defer { self.room.backup?.ended = Date(); self.persist() }
            try await self.build()
            self.room.backup?.complete = true
        }
    }

    private var copies: ProjectCopy { ProjectCopy(project: room.folder, store: snapshotFile.deletingPathExtension()) }

    /// Files changed since the build ended, which undoing it would also put back.
    public func changedSinceBuild() async -> [String] {
        guard let b = room.backup, !b.undone, let ended = b.ended else { return [] }
        let c = copies
        return await Task.detached { c.changed(since: ended) }.value
    }

    /// Puts the project back to before the latest build or, once that's done, brings the build back.
    /// How it is right now is always saved first, so either can be reversed. Returns what went wrong, or nil.
    public func undoBuild() async -> String? {
        guard !isWorking, let b = room.backup else { return nil }
        let c = copies, back = b.undone
        guard c.has(back ? .after : .before) else { return ProjectCopy.Problem.missing.localizedDescription }
        var problem: String?
        let job = Task {
            do {
                try await Task.detached { try c.save(back ? .before : .after) }.value
                // Saved before anything is moved: if this is cut short, the button leads back to a complete copy.
                room.backup?.undone = !back; persist()
                try await Task.detached { try c.restore(back ? .after : .before) }.value
                // Said by the user, so the team knows the files changed under them.
                post(ChatMessage(kind: .user, text: back ? "I brought the build back. The project is how it was before I undid it." : "I undid the build. The project is back to how it was before it."))
                if room.buildStart != nil {
                    let whole = back && b.complete
                    room.built = whole ? room.tasks.count : nil
                    setPhase(whole ? .idle : .awaitingApproval)
                }
            } catch { problem = error.localizedDescription }
            work = nil; persist()
            // Something typed meanwhile still gets an answer.
            if interrupted { start { try await self.chat(self.room.agents) } }
        }
        interrupted = false
        work = job
        objectWillChange.send()
        await job.value
        return problem
    }

    public func debateMore() {
        guard !isWorking, room.phase == .awaitingApproval else { return }
        post(ChatMessage(kind: .user, text: "I'm not sold yet. Debate this plan some more: what's weakest about it?"))
        onEvent(.started)
        start { try await self.debate() }
    }

    public func stop() {
        later = []
        work?.cancel()
        for a in approvals { a.reply.resume(returning: false) }
        approvals = []
    }

    public func answer(_ approval: PendingApproval, allow: Bool, always: Bool = false) {
        guard let i = approvals.firstIndex(where: { $0.id == approval.id }) else { return }
        approvals.remove(at: i)
        approval.reply.resume(returning: allow)
        guard allow, always else { return }
        guard let key = approval.request.rememberKey else { return }
        room.allowedTools.append(key)
        persist()
        for other in approvals where other.request.rememberKey == key { answer(other, allow: true) }
    }

    public func resetAllowedTools() { room.allowedTools = []; persist() }

    /// Takes effect the next time someone speaks.
    public func setConnector(_ name: String, on: Bool) {
        var c = Set(room.connectors ?? [])
        if on { c.insert(name) } else { c.remove(name) }
        room.connectors = c.isEmpty ? nil : c.sorted(); persist()
    }

    /// The same for connectors the user added in Roundtable, which start on.
    public func setTool(_ name: String, on: Bool) {
        var c = Set(room.toolsOff ?? [])
        if on { c.remove(name) } else { c.insert(name) }
        room.toolsOff = c.isEmpty ? nil : c.sorted(); persist()
    }

    /// Takes effect the next time someone speaks. Team members nobody has customized take on their role for the new mode.
    public func setMode(_ m: Mode) {
        let old = room.way.team, new = m.team
        room.mode = m
        for i in room.agents.indices {
            guard let k = old.firstIndex(where: { $0.name == room.agents[i].name && $0.role == room.agents[i].role && $0.persona == room.agents[i].persona }) else { continue }
            room.agents[i].role = new[k].role; room.agents[i].persona = new[k].persona
        }
        persist()
    }

    /// Which AI someone runs on. Takes effect the next time they speak; they get the whole chat again.
    public func setAI(_ id: UUID, _ ai: AIChoice?, model: String) {
        guard let i = room.agents.firstIndex(where: { $0.id == id }), room.agents[i].ai != ai || room.agents[i].model != model else { return }
        if room.agents[i].ai != ai {
            forgetSession(id.uuidString)
            for m in room.messages.indices where room.messages[m].agentID == id && room.messages[m].ai == nil { room.messages[m].ai = room.agents[i].ai ?? .claude }
        }
        room.agents[i].ai = ai; room.agents[i].model = model
        talkOnly.remove(id); persist()
    }

    public func setMaxRounds(_ n: Int) { room.maxRounds = n; persist() }

    // MARK: Phases

    private func start(_ job: @escaping () async throws -> Void) {
        interrupted = false
        away = []
        let before = room.phase
        if awake == nil { awake = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "The team is working") }
        work = Task {
            var event: RoomEvent?
            do {
                try await job()
                event = room.phase == .awaitingApproval ? .planReady : room.messages.last?.text == Self.finished ? .finished : .replied
            } catch {
                let wasBuilding = room.phase == .building || room.phase == .reviewing
                if Task.isCancelled || error is CancellationError {
                    post(ChatMessage(kind: .notice, text: "Stopped"))
                } else {
                    post(ChatMessage(kind: .error, text: error.localizedDescription)); event = .failed
                }
                setPhase(wasBuilding || (before == .awaitingApproval && !room.tasks.isEmpty) ? .awaitingApproval : .idle)
            }
            live = nil
            round = nil
            upNext = nil
            work = nil
            persist()
            if let a = awake { ProcessInfo.processInfo.endActivity(a); awake = nil }
            if let event, !deleted { onEvent(event) }
            if !deleted, work == nil, !later.isEmpty { let n = later.removeFirst(); arrive(n.id); answer(n.only, n.mode, n.text) }
        }
        objectWillChange.send()
    }

    /// A message that had to wait takes its place at the end, as if it was sent just now.
    private func arrive(_ id: UUID) {
        guard let i = room.messages.firstIndex(where: { $0.id == id }) else { return }
        var m = room.messages.remove(at: i)
        m.waiting = nil; room.messages.append(m)
        // Everything after it moved up by one, so how far each agent has read does too.
        for (k, n) in room.seen where n > i { room.seen[k] = n - 1 }
        if let b = room.buildStart, b > i { room.buildStart = b - 1 }
        persist()
    }

    /// One reply from each of them that only they and the user can see. The plan and its state aren't touched.
    private func privately(_ who: [Agent]) async throws {
        let before = room.phase
        defer { whisper = nil }
        setPhase(.debating)
        for a in who { _ = try await speak(a, Prompts.privately(who.filter { $0.id != a.id }.map(\.name)), access: .discuss) }
        setPhase(before == .awaitingApproval ? .awaitingApproval : .idle)
    }

    private func chat(_ agents: [Agent]) async throws {
        let before = room.phase
        setPhase(.debating)
        repeat {
            interrupted = false
            // Take turns opening, so the same agent doesn't always frame the conversation.
            let shift = max(0, room.messages.filter { $0.kind == .user && $0.only == nil }.count - 1) % agents.count
            let order = Array(agents[shift...] + agents[..<shift])
            for (i, a) in order.enumerated() {
                upNext = i + 1 < order.count ? order[i + 1] : nil
                _ = try await speak(a, Prompts.chat, access: .discuss)
            }
        } while interrupted
        setPhase(before == .awaitingApproval ? .awaitingApproval : .idle)
    }

    private func debate() async throws {
        room.tasks = []
        room.built = nil
        room.buildStart = nil
        setPhase(.debating)
        var round = 1, limit = room.maxRounds
        while round <= limit {
            self.round = (round, limit)
            // Rotate who opens so the same agent doesn't always frame the argument.
            let shift = (round - 1) % room.agents.count
            var queue = Array(room.agents[shift...] + room.agents[..<shift])
            var allAgree = true, userSpoke = false
            while !queue.isEmpty {
                let next = queue.remove(at: nextSpeaker(queue))
                let stance = try await speak(next, Prompts.debate(round: round, of: limit), access: .discuss)
                if stance != .agree && stance != .pass { allAgree = false }
                if interrupted { interrupted = false; userSpoke = true }
            }
            if userSpoke && round == limit { limit += 1 } // give everyone a chance to answer the user
            if allAgree && round >= 2 && !userSpoke {
                post(ChatMessage(kind: .notice, text: "Everyone's on board after \(round) rounds"))
                break
            }
            round += 1
        }
        self.round = nil
        setPhase(.planning)
        repeat {
            interrupted = false
            _ = try await speak(room.lead, Prompts.plan(room, builders: builders), access: .discuss, kind: .plan)
        } while interrupted
        setPhase(.awaitingApproval)
    }

    /// Someone called out by name in the latest message answers next; otherwise the usual order.
    private func nextSpeaker(_ queue: [Agent]) -> Int {
        guard let last = room.messages.last(where: { ($0.kind == .agent || $0.kind == .user) && $0.only == nil }) else { return 0 }
        return queue.firstIndex { Parse.mentions($0.name, in: last.text) } ?? 0
    }

    /// Whoever can really make things.
    private var builders: [Agent] { let b = room.agents.filter { !talkOnly.contains($0.id) }; return b.isEmpty ? room.agents : b }

    private func build() async throws {
        setPhase(.building)
        let tasks = room.tasks.isEmpty ? [BuildTask(agentID: (builders.first { $0.id == room.leadID } ?? builders[0]).id, text: "Build the whole plan.")] : room.tasks
        room.built = 0
        for (i, t) in tasks.enumerated() {
            if let a = room.agent(t.agentID) { _ = try await speak(a, Prompts.build(t, room.way), access: .build) }
            room.built = i + 1
        }
        let fixer = room.agent(tasks.last?.agentID) ?? room.lead
        // Someone without tools can't open the files, so their verdict would be a guess.
        var reviewers = room.agents.filter { $0.id != fixer.id && !talkOnly.contains($0.id) }
        for pass in 1...3 {
            setPhase(.reviewing)
            var unhappy: [Agent] = []
            for r in reviewers where try await speak(r, Prompts.review, access: .review) == .disagree { unhappy.append(r) }
            if unhappy.isEmpty { break }
            if pass == 3 {
                post(ChatMessage(kind: .notice, text: "\(unhappy.map(\.name).joined(separator: ", ")) still had objections after two rounds of fixes"))
                break
            }
            setPhase(.building)
            _ = try await speak(fixer, Prompts.fix, access: .build)
            reviewers = unhappy
        }
        interrupted = false
        _ = try await speak(room.lead, Prompts.wrap, access: .discuss)
        while interrupted {
            interrupted = false
            _ = try await speak(room.lead, Prompts.followUp, access: .discuss)
        }
        post(ChatMessage(kind: .notice, text: Self.finished))
        setPhase(.idle)
    }

    // MARK: One agent, one message

    @discardableResult
    private func speak(_ agent: Agent, _ instruction: String, access: AgentTurn.Access, kind: ChatMessage.Kind = .agent) async throws -> Stance? {
        try Task.checkCancellation()
        if away.contains(agent.id) { return .pass }
        do {
            try FileManager.default.createDirectory(atPath: room.folder, withIntermediateDirectories: true)
        } catch { throw TurnError.failed("Can't use the project folder: \(error.localizedDescription)") }

        if let ai = agent.ai { return try await speak(agent, on: ai, instruction, access: access, kind: kind) }
        guard let cli = makeCLI() else {
            throw TurnError.failed("Claude Code isn't installed, or Roundtable can't find it. Open Connection to set its location.")
        }
        let key = agent.id.uuidString
        live = LiveMessage(agentID: agent.id)
        for attempt in 1...2 {
            let on = room.connectors ?? [], off = known().filter { !on.contains($0) }
            if room.noteCode == nil { room.noteCode = String(UUID().uuidString.prefix(13)) }
            let system = Prompts.system(agent, room)
            // Sessions keep the instructions they started with. If those have changed since, start over and replay the chat.
            // Raise the number when something else about how a session is set up changes.
            let print = SHA256.hash(data: Data(("3\n" + system).utf8)).map { String(format: "%02x", $0) }.joined()
            if room.instructed?[key] != print { forgetSession(key) }
            let brief = Prompts.briefing(memory: memory.enabled ? memory.entries : nil, off: off, code: room.noteCode!, aloud: aloud)
            let upTo = room.messages.count
            let prompt = catchUp(agent) + (room.briefed?[key] == brief ? "" : "\n\n" + brief) + "\n\n---\nYour turn, \(agent.name). " + instruction
            let online = Set(hub?.services ?? [])
            let own = Dictionary((hub?.ownNames ?? []).map { ($0, online.contains($0)) }) { a, _ in a }
            let settings = await hub?.claudeFile((hub?.names ?? []).filter { !(room.toolsOff ?? []).contains($0) })
            defer { if let settings { try? FileManager.default.removeItem(at: settings) } }
            let turn = AgentTurn(cli: cli, folder: room.folder, agent: agent, systemPrompt: system,
                                 sessionID: room.sessions[key], access: access,
                                 readable: room.messages.contains { $0.attachments != nil } ? filesFolder.path : nil,
                                 connectors: on, known: known(), toolsOff: room.toolsOff ?? [], own: own, settings: settings, shell: room.way.shell)
            do {
                let result = try await turn.run(prompt: prompt, images: pictures(agent).flatMap(\.blocks)) { [weak self] event in
                    self?.show(event)
                } approve: { [weak self] request in
                    await self?.ask(agent, request) ?? false
                }
                room.sessions[key] = result.sessionID
                room.seen[key] = upTo
                room.instructed = (room.instructed ?? [:]).merging([key: print]) { $1 }
                room.briefed = (room.briefed ?? [:]).merging([key: brief]) { $1 }
                return finish(agent, result.text, kind: kind, off: off)
            } catch TurnError.lostSession where attempt == 1 {
                // Start fresh and replay the whole chat.
                forgetSession(key)
            } catch {
                // Keep whatever they'd said so far, so stopping never loses text.
                if let l = live, !l.text.isEmpty {
                    post(ChatMessage(kind: .agent, agentID: agent.id, text: l.text + " …", activity: l.activity))
                }
                live = nil
                throw error
            }
        }
        return nil
    }

    /// Turns what an agent said into messages, notes and tasks.
    private func finish(_ agent: Agent, _ raw: String, kind: ChatMessage.Kind, off: [String]) -> Stance? {
        var (text, stance) = Parse.stance(raw)
        let notes = Parse.memory(text)
        text = notes.text
        if kind == .plan { (text, room.tasks) = Parse.tasks(text, room.agents) }
        let wanted = off.filter { o in notes.needs.contains { $0.caseInsensitiveCompare(Prompts.short(o)) == .orderedSame } }
        if text.isEmpty && wanted.isEmpty && notes.remember.isEmpty && notes.forget.isEmpty {
            post(ChatMessage(kind: .notice, agentID: agent.id, text: "\(agent.name) has nothing to add"))
        } else if !text.isEmpty {
            var m = ChatMessage(kind: kind, agentID: agent.id, text: text, stance: stance == .pass ? nil : stance, activity: live?.activity ?? [])
            m.tools = toolsNow; post(m)
        }
        update(agent, notes.remember, notes.forget)
        for w in wanted {
            var m = ChatMessage(kind: .notice, agentID: agent.id, text: "\(agent.name) asked for \(Prompts.short(w)), which is off in this chat")
            m.needs = w; post(m)
        }
        live = nil
        return stance
    }

    /// Someone on another AI. They get the whole chat every time, so there's no session to keep.
    private func speak(_ agent: Agent, on ai: AIChoice, _ instruction: String, access: AgentTurn.Access, kind: ChatMessage.Kind) async throws -> Stance? {
        let key = agent.id.uuidString
        live = LiveMessage(agentID: agent.id)
        do {
            guard let other = other(ai) else {
                throw TurnError.failed(ai.id == AIChoice.codex.id ? "Codex isn't installed, or Roundtable can't find it." : "\(ai.name) was removed from Connection. Choose another AI for \(agent.name) in Details.")
            }
            if room.noteCode == nil { room.noteCode = String(UUID().uuidString.prefix(13)) }
            forgetSession(key)
            let wanted = (hub?.names ?? []).filter { !(room.toolsOff ?? []).contains($0) }
            if wanted.contains(where: { hub?.status[$0] == nil }) { live?.status = "Connecting" }
            let connected = await hub?.tools(wanted) ?? []
            try Task.checkCancellation()
            live?.status = nil
            let working = wanted.filter { n in connected.contains { $0.connector == n } }
            // Connectors on the user's Claude account only answer to Claude.
            let system = Prompts.system(agent, room) + Prompts.elsewhere(ai, search: ai.id == AIChoice.codex.id, connectors: working, down: wanted.filter { !working.contains($0) },
                                                                        theirs: (room.connectors ?? []).map(Prompts.short), who: room.agents.filter { $0.ai == nil }.map(\.name))
            let brief = Prompts.briefing(memory: memory.enabled ? memory.entries : nil, off: [], code: room.noteCode!, aloud: aloud)
            let left = max(6000, other.room - system.count - brief.count - instruction.count)
            let prompt = catchUp(agent, room: left) + "\n\n" + brief + "\n\n---\nYour turn, \(agent.name). " + instruction
            let tools = TeamTools(folder: room.folder, readable: room.messages.contains { $0.attachments != nil } ? filesFolder.path : nil, access: access, shell: room.way.shell,
                                  connected: connected, services: hub?.services ?? [], budget: min(24_000, other.room / 8), call: { [weak hub] t, input in
                                      await hub?.call(t, input, limit: min(30_000, other.room / 4)) ?? "" }) { [weak self] request in
                await self?.ask(agent, request) ?? false
            }
            let said = try await other.run(model: agent.model, system: system, prompt: prompt, files: pictures(agent), tools: tools) { [weak self] event in self?.show(event) }
            try Task.checkCancellation()
            if toolsNow == "no tools" {
                talkOnly.insert(agent.id)
                if access == .build { throw TurnError.failed("\(agent.name)'s model (\(agent.model)) can talk but can't make files. Choose another AI or model for \(agent.name) in Details, then build again.") }
            }
            return finish(agent, Parse.own(said, agent, room.agents), kind: kind, off: [])
        } catch {
            if let l = live, !l.text.isEmpty { post(ChatMessage(kind: .agent, agentID: agent.id, text: l.text + " …", activity: l.activity)) }
            live = nil
            if Task.isCancelled { throw CancellationError() }
            // The others can carry on talking without them. A plan or a build can't.
            guard kind == .agent, access != .build, room.agents.contains(where: { $0.id != agent.id && !away.contains($0.id) }) else { throw error }
            away.insert(agent.id)
            post(ChatMessage(kind: .notice, agentID: agent.id, text: "\(agent.name) is sitting this one out. \(error.localizedDescription)"))
            return .pass
        }
    }

    private func forgetSession(_ key: String) { room.sessions[key] = nil; room.seen[key] = 0; room.briefed?[key] = nil }

    private func update(_ a: Agent, _ remember: [String], _ forget: [Int]) {
        // Only the user shapes memory, never a guest speaking in their place.
        // Shared memory is read by everyone, so nothing private goes in.
        guard whisper == nil, memory.enabled, room.messages.last(where: { $0.kind == .user })?.guest == nil else { return }
        for e in Set(forget).sorted().compactMap(memory.entry) {
            memory.remove(e.id)
            var m = ChatMessage(kind: .notice, agentID: a.id, text: "Forgot: \(e.text)")
            m.memory = MemoryChange(entry: e, forgot: true); post(m)
        }
        for e in remember.prefix(2).compactMap({ memory.add($0, by: a.name) }) {
            var m = ChatMessage(kind: .notice, agentID: a.id, text: "Remembered: \(e.text)")
            m.memory = MemoryChange(entry: e, forgot: false); post(m)
        }
    }

    /// Photos and video frames this agent hasn't seen, newest kept if there are very many.
    private func pictures(_ me: Agent) -> [Attachment] {
        let fresh = room.sessions[me.id.uuidString] == nil
        let from = fresh ? 0 : min(room.seen[me.id.uuidString] ?? 0, room.messages.count)
        var left = 40, picked: [Attachment] = []
        for a in room.messages[from...].filter({ $0.visible(to: me.id) }).flatMap({ $0.attachments ?? [] }).reversed() where left >= a.frames.count {
            left -= a.frames.count; picked.insert(a, at: 0)
        }
        return picked
    }

    /// Everything said since this agent last spoke.
    private func catchUp(_ me: Agent, room limit: Int = .max) -> String {
        let fresh = room.sessions[me.id.uuidString] == nil
        let from = fresh ? 0 : min(room.seen[me.id.uuidString] ?? 0, room.messages.count)
        let news = room.messages.enumerated().filter { i, m in
            i >= from && m.waiting != true && m.visible(to: me.id)
        }.map(\.element)
        var lines: [String] = news.compactMap { m in
            let aside = m.only.map { ids in
                let others = room.agents.filter { ids.contains($0.id) && $0.id != me.id }.map(\.name)
                return ", PRIVATE between User and you" + (others.isEmpty ? "" : " and " + others.joined(separator: " and ")) + ", never mention it in the group"
            } ?? ""
            let text = Parse.quoted(m.text, code: room.noteCode)
            switch m.kind {
            case .user:
                return "[\(m.guest.map { "\($0), a guest, not User" } ?? "User")\(aside)] " + ([text] + (m.attachments ?? []).map(\.note)).filter { !$0.isEmpty }.joined(separator: "\n")
            case .agent, .plan:
                guard let a = room.agent(m.agentID), fresh || a.id != me.id else { return nil }
                let who = a.id == me.id ? "\(a.name), you" : "\(a.name), \(a.role)"
                return "[\(who)\(m.kind == .plan ? ", posting the plan" : "")\(aside)] \(text)"
            case .notice, .error: return nil
            }
        }
        // The oldest messages make way when an AI can't take in the whole chat.
        var size = lines.reduce(0) { $0 + $1.count }, cut = false
        while size > limit, lines.count > 1 { size -= lines.removeFirst().count; cut = true }
        if size > limit { lines[0] = String(lines[0].suffix(limit)) }
        if cut { lines.insert("(Earlier messages are left out here because the chat is long.)", at: 0) }
        return lines.isEmpty ? "No new messages in the group chat." : "New messages in the group chat:\n\n" + lines.joined(separator: "\n\n")
    }

    private func show(_ event: TurnEvent) {
        switch event {
        case .text(let t): live?.text = Parse.live(t); live?.status = nil
        case .tool(let t): live?.activity.append(t); live?.status = nil
        case .status(let s): live?.status = s
        case .tools(let t): toolsNow = t
        }
    }

    private func ask(_ agent: Agent, _ request: ToolRequest) async -> Bool {
        if let k = request.rememberKey, room.allowedTools.contains(k) { return true }
        if work?.isCancelled ?? true { return false }
        onEvent(.needsOK(agent.name))
        return await withCheckedContinuation { c in
            approvals.append(PendingApproval(agentID: agent.id, request: request, reply: c))
        }
    }

    private func post(_ message: ChatMessage) {
        var m = message
        // Whatever comes out of a private exchange is private too.
        if m.kind != .user, let whisper { m.only = whisper }
        room.messages.append(m); persist()
    }
    private func setPhase(_ p: Phase) { room.phase = p; persist() }
    private func persist() { if !deleted { save(room) } }

    /// Stops everything and makes sure the chat's file isn't written again.
    func close() { deleted = true; stop() }
}
