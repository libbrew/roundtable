import Foundation

public enum ConnectorStatus: Equatable, Sendable {
    case checking, ready(Int), needsSignIn, signingIn, failed(String)
}

/// Every connector the user added, whichever AI ends up using it. Keeps the connections open between messages.
@MainActor
public final class ConnectorHub: ObservableObject {
    @Published public private(set) var status: [String: ConnectorStatus] = [:]
    /// All of their names, in order.
    @Published public private(set) var names: [String] = []

    /// Connectors added while Claude Code isn't installed. With it, they go into its settings, so its terminal has them too.
    private let own: URL
    private let folder: URL
    private let makeCLI: () -> ClaudeCLI?
    private var open: [String: (print: String, connector: Connector)] = [:]
    private var opening: [String: (print: String, task: Task<Connector, Error>)] = [:]
    private var tried: [String: Date] = [:]
    private var signing: Task<Void, Error>?

    init(folder: URL, makeCLI: @escaping () -> ClaudeCLI?) {
        self.folder = folder; self.makeCLI = makeCLI
        own = folder.appendingPathComponent("added.json")
        // Anything left from a run that was cut short.
        for f in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where f.lastPathComponent.hasPrefix("turn-") { try? FileManager.default.removeItem(at: f) }
        reload()
    }

    // MARK: What there is

    private static func servers(_ path: String) -> [String: [String: Any]] {
        (Importer.object(path)?["mcpServers"] as? [String: Any] ?? [:]).compactMapValues { $0 as? [String: Any] }
    }
    private var mine: [String: [String: Any]] { Self.servers(own.path) }
    private var all: [String: [String: Any]] { mine.merging(Self.servers(NSHomeDirectory() + "/.claude.json")) { $1 } }

    public func reload() {
        let now = all
        for (n, o) in open where now[n].map(Self.print) != o.print { Task { await o.connector.close() }; open[n] = nil }
        for n in status.keys where now[n] == nil { status[n] = nil }
        let sorted = now.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if names != sorted { names = sorted }
    }

    private static func print(_ c: [String: Any]) -> String { (try? JSONSerialization.data(withJSONObject: c, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? "" }

    /// Services online, where an action can't be taken back.
    var services: [String] { all.filter { ($0.value["url"] as? String).map { !AIService.local($0) } ?? false }.map(\.key) }
    var ownNames: [String] { Array(mine.keys) }
    public func address(_ name: String) -> String? { all[name]?["url"] as? String }

    // MARK: Changing it

    /// Returns what went wrong, or nil.
    public func add(_ name: String, json: String) async -> String? {
        guard let c = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return "Those settings can't be read." }
        if let u = c["url"] as? String, !u.contains("${"), let p = AIService.problem(u) { return p }
        if let cli = makeCLI() {
            // Settings go in through standard input, so keys never show up in the list of running programs.
            let r = await cli.command(["mcp", "add-json", "--scope", "user", name, "-"], input: json)
            reload()
            return r.ok ? nil : String((r.err.isEmpty ? r.out : r.err).prefix(300))
        }
        guard all[name] == nil else { return "There's already one called \(name)." }
        var m = mine; m[name] = c
        let ok = write(m); reload()
        return ok ? nil : "It couldn't be saved."
    }

    public func remove(_ name: String) async -> String? {
        if let u = address(name) { await Tokens.shared.save(u, nil) }
        var problem: String?
        if mine[name] != nil { var m = mine; m[name] = nil; if !write(m) { problem = "It couldn't be removed." } }
        else if let cli = makeCLI() {
            let r = await cli.command(["mcp", "remove", "--scope", "user", name])
            if !r.ok { problem = String((r.err.isEmpty ? r.out : r.err).prefix(300)) }
        } else { problem = "It belongs to Claude Code, which isn't installed any more." }
        reload()
        return problem
    }

    private func write(_ servers: [String: Any]) -> Bool { Self.write(["mcpServers": servers], to: own, in: folder) }

    /// Only this user can read it, from the moment it exists.
    private static func write(_ j: [String: Any], to file: URL, in folder: URL) -> Bool {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let d = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .withoutEscapingSlashes]) else { return false }
        let temp = folder.appendingPathComponent("turn-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temp.path, contents: d, attributes: [.posixPermissions: 0o600]) else { return false }
        return rename(temp.path, file.path) == 0
    }

    // MARK: Connecting

    /// Connects, or returns the connection that's already open.
    private func connect(_ name: String) async throws -> Connector {
        guard let config = all[name] else { throw ConnectorProblem.failed("It was removed.") }
        let print = Self.print(config)
        if let o = open[name], o.print == print, await o.connector.isAlive { return o.connector }
        if let o = opening[name], o.print == print { return try await o.task.value }
        let task = Task { () -> Connector in
            let c = Connector(name: name, config: config)
            do { try await c.start(); return c } catch { await c.close(); throw error }
        }
        opening[name] = (print, task)
        if status[name] == nil { status[name] = .checking }
        defer { opening[name] = nil; tried[name] = Date() }
        do {
            let c = try await task.value
            if let old = open[name]?.connector { await old.close() }
            open[name] = (print, c)
            status[name] = .ready(await c.tools.count)
            return c
        } catch {
            open[name] = nil
            note(name, error)
            throw error
        }
    }

    private func note(_ name: String, _ error: Error) {
        if case ConnectorProblem.needsSignIn = error { status[name] = .needsSignIn } else if !(error is CancellationError) { status[name] = .failed(error.localizedDescription) }
    }

    /// Tries every connector again and updates its status.
    public func check() async {
        reload()
        await withTaskGroup(of: Void.self) { g in
            for n in names where status[n] != .signingIn { g.addTask { _ = try? await self.fresh(n) } }
        }
    }
    private func fresh(_ n: String) async throws {
        // An open connection is asked, not replaced: an agent may be using it.
        if let o = open[n], o.print == all[n].map(Self.print) {
            do { try await o.connector.list(); status[n] = .ready(await o.connector.tools.count); return } catch { await o.connector.close(); open[n] = nil }
        }
        _ = try await connect(n)
    }

    /// Everything the given connectors can do. Ones that don't work are skipped, and not tried again for a minute.
    func tools(_ wanted: [String]) async -> [ConnectorTool] {
        reload()
        var ready: [String] = []
        for n in wanted where names.contains(n) {
            if case .failed = status[n], Date().timeIntervalSince(tried[n] ?? .distantPast) < 60 { continue }
            if status[n] == .needsSignIn || status[n] == .signingIn { continue }
            ready.append(n)
        }
        let found = await withTaskGroup(of: (Int, [ConnectorTool]).self) { g -> [(Int, [ConnectorTool])] in
            for (i, n) in ready.enumerated() { g.addTask { (i, (try? await self.connect(n).tools) ?? []) } }
            var out: [(Int, [ConnectorTool])] = []; for await x in g { out.append(x) }; return out
        }
        return found.sorted { $0.0 < $1.0 }.flatMap(\.1)
    }

    func call(_ t: ConnectorTool, _ input: [String: Any], limit: Int) async -> String {
        do { return try await connect(t.connector).call(t.name, input, limit: limit) } catch is CancellationError { return "Stopped." } catch {
            if case ConnectorProblem.needsSignIn = error { note(t.connector, error); return "\(t.connector) needs User to sign in again, in Connectors." }
            return "That didn't work: \(error.localizedDescription)"
        }
    }

    // MARK: Signing in

    public func signIn(_ name: String, open show: @escaping @MainActor (URL) -> Void) async -> String? {
        guard let url = address(name) else { return "This one doesn't need a sign-in." }
        signing?.cancel()
        status[name] = .signingIn
        let job = Task { try await SignIn.run(url, open: show) }
        signing = job
        do { try await job.value } catch {
            status[name] = .needsSignIn
            return error is CancellationError ? nil : error.localizedDescription
        }
        do { try await fresh(name); return nil } catch { return error.localizedDescription }
    }
    public func cancelSignIn() { signing?.cancel() }

    // MARK: For agents on Claude Code

    /// A private settings file for one message: connectors Claude Code doesn't know, and sign-ins made here. Delete it afterwards.
    func claudeFile(_ wanted: [String]) async -> URL? {
        let known = all, extra = mine
        var out: [String: Any] = [:]
        for n in wanted {
            guard var c = known[n] else { continue }
            var changed = extra[n] != nil
            if let u = c["url"] as? String, let t = try? await Tokens.shared.get(u) {
                var h = c["headers"] as? [String: String] ?? [:]
                h["Authorization"] = "Bearer " + t; c["headers"] = h; changed = true
            }
            if changed { out[n] = c }
        }
        guard !out.isEmpty else { return nil }
        let f = folder.appendingPathComponent("turn-\(UUID().uuidString).json")
        return Self.write(["mcpServers": out], to: f, in: folder) ? f : nil
    }

    func closeAll() { for o in open.values { Task { await o.connector.close() } }; open = [:] }

    /// For `EngineCheck`: gets as far as the sign-in page, then stops.
    public static func probe(_ url: String) async -> String {
        final class Box: @unchecked Sendable { var page: URL?; var job: Task<Void, Error>? }
        let b = Box()
        b.job = Task { try await SignIn.run(url) { b.page = $0; b.job?.cancel() } }
        do { try await b.job!.value; return "signed in?" } catch { return b.page.map { "ok \($0.host ?? "")" } ?? "NO \(error.localizedDescription)" }
    }
}
