import Foundation

@MainActor
public final class Store: ObservableObject {
    @Published public private(set) var rooms: [RoomEngine] = []
    @Published public var mode: ConnectionMode { didSet { defaults.set(mode.rawValue, forKey: "mode") } }
    @Published public var customPath: String { didSet { defaults.set(customPath, forKey: "claudePath") } }
    @Published public var loadProblem: String?
    public let memory: TeamMemory
    /// Connectors on the user's Claude account. Every chat starts with all of them off.
    @Published public var connectors: [String] { didSet { defaults.set(connectors, forKey: "connectors") } }

    /// Connectors the user added, for agents on any AI.
    public private(set) var hub: ConnectorHub!

    /// Services the user added, such as Gemini or OpenRouter.
    @Published public private(set) var services: [AIService] { didSet { defaults.set(try? JSONEncoder().encode(services), forKey: "services") } }
    /// What each AI offers, by its id. Filled in when someone looks.
    @Published public private(set) var models: [String: Result<[AIModel], Error>] = [:]

    /// Told about anything worth a notification.
    public var onEvent: (RoomEngine, RoomEvent) -> Void = { _, _ in }

    private let defaults: UserDefaults
    private let dir: URL

    public init() {
        let test = ProcessInfo.processInfo.environment["ROUNDTABLE_HOME"]
        defaults = test == nil ? .standard : UserDefaults(suiteName: "roundtable-test")!
        let base = test.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Roundtable")
        dir = base.appendingPathComponent("rooms")
        connectors = defaults.stringArray(forKey: "connectors") ?? []
        services = defaults.data(forKey: "services").flatMap { try? JSONDecoder().decode([AIService].self, from: $0) } ?? []
        memory = TeamMemory(file: base.appendingPathComponent("memory.json"), defaults: defaults)
        mode = test != nil ? .account : ConnectionMode(rawValue: defaults.string(forKey: "mode") ?? "") ?? .claudeSettings
        customPath = defaults.string(forKey: "claudePath") ?? ""
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var loaded: [Room] = [], bad = 0
        for f in files where f.pathExtension == "json" {
            if let d = try? Data(contentsOf: f), let r = try? JSONDecoder().decode(Room.self, from: d), !r.agents.isEmpty { loaded.append(r) } else { bad += 1 }
        }
        hub = ConnectorHub(folder: base.appendingPathComponent("connectors")) { [weak self] in self?.cli() }
        rooms = loaded.sorted { $0.created > $1.created }.map(engine)
        if bad > 0 { loadProblem = "\(bad) saved chat\(bad == 1 ? "" : "s") couldn't be opened. The files are still in \(dir.path)." }
    }

    public func cli() -> ClaudeCLI? { ClaudeCLI(mode: mode, customPath: customPath) }

    public nonisolated static let ollamaURL = ProcessInfo.processInfo.environment["ROUNDTABLE_TEST_OLLAMA"] ?? "http://127.0.0.1:11434"

    public func other(_ ai: AIChoice) -> OtherAI? {
        switch ai.id {
        case AIChoice.codex.id: return CodexCLI().map(OtherAI.codex)
        case AIChoice.ollama.id: return .chat(ChatEndpoint(ollama: Self.ollamaURL))
        default: return services.first { $0.id == ai.id }.map { .chat(ChatEndpoint(service: $0)) }
        }
    }

    public func refreshModels(_ ai: AIChoice) async {
        guard let o = other(ai) else { models[ai.id] = .failure(TurnError.failed("\(ai.name) isn't installed.")); return }
        do { models[ai.id] = .success(try await o.models()) } catch { models[ai.id] = .failure(error) }
    }

    /// Returns what's wrong, or nil when it was added.
    public func addService(_ s: AIService, key: String) -> String? {
        if let p = AIService.problem(s.url) { return p }
        if !key.isEmpty, !Keys.set(key, s.id) { return "The key couldn't be saved in your keychain." }
        services.append(s)
        return nil
    }

    public func removeService(_ s: AIService) { services.removeAll { $0.id == s.id }; models[s.id] = nil; Keys.remove(s.id) }

    private var checked = Date.distantPast

    public func refreshConnectors() async {
        hub.reload()
        checked = Date()
        if let found = await cli()?.accountConnectors() { connectors = found }
    }

    /// After the user has been elsewhere, perhaps connecting something on claude.ai.
    public func refreshConnectorsIfStale() async {
        if Date().timeIntervalSince(checked) > 120 { await refreshConnectors() }
    }

    private func files(_ id: UUID) -> URL { dir.deletingLastPathComponent().appendingPathComponent("attachments/\(id)") }

    private func engine(_ room: Room) -> RoomEngine {
        let e = RoomEngine(room: room, files: files(room.id), memory: memory, known: { [weak self] in self?.connectors ?? [] }, makeCLI: { [weak self] in self?.cli() }, other: { [weak self] in self?.other($0) }, hub: hub, save: { [dir] room in
            guard let d = try? JSONEncoder().encode(room) else { return }
            try? d.write(to: dir.appendingPathComponent("\(room.id).json"), options: .atomic)
        })
        e.onEvent = { [weak self, weak e] in if let e { self?.onEvent(e, $0) } }
        return e
    }

    public func add(_ room: Room) -> RoomEngine {
        let e = engine(room)
        rooms.insert(e, at: 0)
        return e
    }

    /// Removes the chat only. The project folder is never touched.
    public func remove(_ e: RoomEngine) {
        e.close()
        rooms.removeAll { $0.id == e.id }
        try? FileManager.default.trashItem(at: dir.appendingPathComponent("\(e.id).json"), resultingItemURL: nil)
        try? FileManager.default.trashItem(at: files(e.id), resultingItemURL: nil)
        try? FileManager.default.removeItem(at: e.snapshotFile)
        // The undo copy can hold edits that exist nowhere else.
        try? FileManager.default.trashItem(at: e.snapshotFile.deletingPathExtension(), resultingItemURL: nil)
    }

    public var isWorking: Bool { rooms.contains(where: \.isWorking) }
    /// Another chat busy in the same folder, so its files shouldn't be moved around.
    public func busyElsewhere(_ e: RoomEngine) -> Bool {
        let real = { (r: RoomEngine) in URL(fileURLWithPath: r.room.folder).resolvingSymlinksInPath().path }
        return rooms.contains { $0.id != e.id && $0.isWorking && real($0) == real(e) }
    }

    public func stopAll() { rooms.forEach { $0.stop() }; hub.closeAll() }
}
