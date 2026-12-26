import Foundation

/// Speaks MCP to one connector, either a program on this Mac or a service online. Used for agents that don't run on Claude Code.
enum ConnectorProblem: LocalizedError {
    case needsSignIn, failed(String)
    var errorDescription: String? {
        switch self {
        case .needsSignIn: return "Needs you to sign in"
        case .failed(let m): return m
        }
    }
}

struct ConnectorTool: @unchecked Sendable {
    let connector: String, name: String, about: String, schema: [String: Any]
    /// How Claude Code would name it, so approvals and "always allow" mean the same thing for everyone.
    var full: String { ToolPolicy.id(connector) + "__" + name }
}

actor Connector {
    let name: String
    private let config: [String: Any]
    private(set) var tools: [ConnectorTool] = []
    private var program: Program?
    private var session: String?
    private var version = "2025-06-18"
    private var next = 0
    private var url: String? { config["url"] as? String }

    init(name: String, config: [String: Any]) { self.name = name; self.config = config }

    func start() async throws {
        if (config["type"] as? String) == "sse" { throw ConnectorProblem.failed("It uses an older kind of connection that only works for agents on Claude.") }
        if url == nil { program = try Program(config) }
        try await hello()
        try await list()
    }

    /// Asks what it can do, which also shows it's still working.
    func list() async throws {
        var cursor: String?, all: [ConnectorTool] = []
        repeat {
            let r = try await ask("tools/list", cursor.map { ["cursor": $0] } ?? [:], timeout: 30)
            for t in r["tools"] as? [[String: Any]] ?? [] {
                guard let n = t["name"] as? String, !n.isEmpty else { continue }
                all.append(ConnectorTool(connector: name, name: n, about: String((t["description"] as? String ?? t["title"] as? String ?? n).prefix(1200)), schema: t["inputSchema"] as? [String: Any] ?? ["type": "object"]))
            }
            cursor = r["nextCursor"] as? String
        } while cursor != nil && all.count < 500
        tools = all
    }

    private func hello() async throws {
        session = nil
        // The first run of a program may have to download it.
        let r = try await ask("initialize", ["protocolVersion": "2025-06-18", "capabilities": [String: Any](), "clientInfo": ["name": "Roundtable", "version": "1.0"]], timeout: url == nil ? 90 : 30)
        if let v = r["protocolVersion"] as? String { version = v }
        try await tell("notifications/initialized")
    }

    var isAlive: Bool { program?.isAlive ?? true }
    func close() { program?.close() }

    /// Runs a tool and returns what it said, as text.
    func call(_ tool: String, _ input: [String: Any], limit: Int) async throws -> String {
        let r = try await ask("tools/call", ["name": tool, "arguments": input], timeout: 300)
        var parts: [String] = []
        for b in r["content"] as? [[String: Any]] ?? [] {
            switch b["type"] as? String {
            case "text": parts.append(b["text"] as? String ?? "")
            case "resource": let x = b["resource"] as? [String: Any]; parts.append(x?["text"] as? String ?? "(a file: \(x?["uri"] as? String ?? "unnamed"))")
            case "resource_link": parts.append("(a link: \(b["uri"] as? String ?? ""))")
            case let kind?: parts.append("(\(kind), which can't be shown here)")
            case nil: break
            }
        }
        var text = parts.filter { !$0.isEmpty }.joined(separator: "\n")
        if text.isEmpty, let s = r["structuredContent"], let d = try? JSONSerialization.data(withJSONObject: s, options: [.fragmentsAllowed, .withoutEscapingSlashes]) { text = String(decoding: d, as: UTF8.self) }
        if text.count > limit { text = text.prefix(limit) + "\n(cut off here; ask for less to see the rest)" }
        if text.isEmpty { text = "Done. It sent nothing back." }
        return r["isError"] as? Bool == true ? "The connector reported a problem: \(text)" : text
    }

    // MARK: Messages

    private func tell(_ method: String) async throws {
        let d = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": method])
        if let program { program.send(d) } else { _ = try await post(d, id: nil, timeout: 30) }
    }

    private func ask(_ method: String, _ params: [String: Any], timeout: Double) async throws -> [String: Any] {
        next += 1
        let id = next
        let d = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params] as [String: Any])
        let answer: Data
        if let program { answer = try await program.ask(id, d, timeout: timeout) } else {
            guard let a = try await post(d, id: id, timeout: timeout, starting: method == "initialize") else { throw ConnectorProblem.failed("It didn't answer.") }
            answer = a
        }
        let j = try JSONSerialization.jsonObject(with: answer) as? [String: Any] ?? [:]
        if let e = j["error"] as? [String: Any] { throw ConnectorProblem.failed(String((e["message"] as? String ?? "It reported an error.").prefix(400))) }
        return j["result"] as? [String: Any] ?? [:]
    }

    private func post(_ body: Data, id: Int?, timeout: Double, starting: Bool = false) async throws -> Data? {
        guard let raw = url.flatMap({ Self.fill($0) }), let u = URL(string: raw) else { throw ConnectorProblem.failed("Its address needs a setting that isn't on this Mac.") }
        if let p = AIService.problem(raw) { throw ConnectorProblem.failed(p) }
        var renewed = false, restarted = false
        while true {
            var r = URLRequest(url: u, timeoutInterval: timeout)
            r.httpMethod = "POST"; r.httpBody = body
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if !starting { r.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
            if let session, !starting { r.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
            for (k, v) in config["headers"] as? [String: String] ?? [:] {
                guard let v = Self.fill(v) else { throw ConnectorProblem.failed("It needs a key that isn't on this Mac.") }
                r.setValue(v, forHTTPHeaderField: k)
            }
            let token = try await Tokens.shared.get(raw)
            if let token { r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
            do {
                let (bytes, response) = try await Web.session.bytes(for: r)
                guard let h = response as? HTTPURLResponse else { return nil }
                switch h.statusCode {
                case 200...299: break
                case 401:
                    // One try with a fresh token before bothering the user.
                    if let token, !renewed, try await Tokens.shared.renew(raw, instead: token) != nil { renewed = true; continue }
                    throw ConnectorProblem.needsSignIn
                case 404 where session != nil && !starting && !restarted:
                    // The service forgot us. Say hello again and repeat the question.
                    restarted = true; try await hello(); continue
                default:
                    var d = Data(); for try await b in bytes { d.append(b); if d.count > 2000 { break } }
                    let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
                    let why = (j?["error"] as? [String: Any])?["message"] as? String ?? j?["error_description"] as? String ?? j?["message"] as? String
                    throw ConnectorProblem.failed("It answered with an error (\(h.statusCode))." + (why.map { " " + $0.prefix(300) } ?? ""))
                }
                if starting { session = h.value(forHTTPHeaderField: "Mcp-Session-Id") }
                guard let id else { return nil }
                if h.value(forHTTPHeaderField: "Content-Type")?.contains("event-stream") == true {
                    var held = ""
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { if line.hasPrefix("event:") || line.hasPrefix("id:") { held = "" }; continue }
                        held += line.dropFirst(5)
                        guard held.utf8.count < 20_000_000 else { throw ConnectorProblem.failed("It sent back too much.") }
                        guard let j = try? JSONSerialization.jsonObject(with: Data(held.utf8)) as? [String: Any] else { continue }
                        if (j["id"] as? Int) == id, j["method"] == nil { return Data(held.utf8) }
                        held = ""
                    }
                    throw ConnectorProblem.failed("It stopped before answering.")
                }
                var d = Data(); for try await b in bytes { d.append(b); if d.count > 20_000_000 { throw ConnectorProblem.failed("It sent back too much.") } }
                return d
            } catch let e as URLError {
                if e.code == .cancelled { throw CancellationError() }
                throw ConnectorProblem.failed(AIService.local(raw) ? "Not answering. Is its app open?" : e.code == .timedOut ? "It took too long to answer." : "Couldn't connect. \(e.localizedDescription)")
            }
        }
    }

    /// Fills in ${NAME} and ${NAME:-fallback} the way Claude Code does. Nil when a value is missing.
    static func fill(_ s: String) -> String? {
        var out = s
        for m in s.matches(of: #/\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}/#) {
            guard let v = ProcessInfo.processInfo.environment[String(m.1)] ?? m.2.map(String.init) else { return nil }
            out = out.replacingOccurrences(of: String(m.0), with: v)
        }
        return out
    }
}

/// Web requests that never carry a key or token to a different site.
enum Web {
    private final class SameSite: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest n: URLRequest) async -> URLRequest? {
            guard let a = task.originalRequest, let from = a.url, let to = n.url, from.host == to.host, from.port == to.port, from.scheme == to.scheme, [307, 308].contains(r.statusCode) || a.httpMethod == "GET" else { return nil }
            var again = a; again.url = to; return again
        }
    }
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false; c.timeoutIntervalForResource = 900
        return URLSession(configuration: c, delegate: SameSite(), delegateQueue: nil)
    }()
}

/// A connector that is a program on this Mac: one JSON message per line, in and out.
private final class Program: @unchecked Sendable {
    private let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
    private let lock = NSLock()
    private var waiting: [Int: CheckedContinuation<Data, Error>] = [:]
    private var over = false, lastWords = ""

    init(_ c: [String: Any]) throws {
        guard let command = (c["command"] as? String).flatMap(Connector.fill) else { throw ConnectorProblem.failed("It has no command to run.") }
        let args = c["args"] as? [String] ?? []
        let filled = args.compactMap(Connector.fill)
        var env: [String: String] = [:]
        // Only what programs need to start. Keys Roundtable was launched with aren't its business.
        for k in ["HOME", "USER", "LOGNAME", "SHELL", "LANG", "LC_ALL", "TMPDIR", "__CF_USER_TEXT_ENCODING"] { env[k] = ProcessInfo.processInfo.environment[k] }
        env["PATH"] = ClaudeCLI.shellPath
        for (k, v) in c["env"] as? [String: String] ?? [:] {
            guard let v = Connector.fill(v) else { throw ConnectorProblem.failed("It needs \(k), which isn't set on this Mac.") }
            env[k] = v
        }
        guard filled.count == args.count else { throw ConnectorProblem.failed("It needs a setting that isn't on this Mac.") }
        let found = command.contains("/") ? (command as NSString).expandingTildeInPath
            : ClaudeCLI.shellPath.split(separator: ":").map { "\($0)/\(command)" }.first(where: FileManager.default.isExecutableFile)
        guard let found, FileManager.default.isExecutableFile(atPath: found) else { throw ConnectorProblem.failed("It needs \((command as NSString).lastPathComponent), which isn't installed on this Mac.") }
        process.executableURL = URL(fileURLWithPath: found); process.arguments = filled; process.environment = env
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        // Writing to a program that has quit must not take Roundtable down with it.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try process.run() } catch { throw ConnectorProblem.failed("It couldn't be started. \(error.localizedDescription)") }
        let out = output.fileHandleForReading, err = errors.fileHandleForReading
        Thread.detachNewThread { [self] in
            var buffer = Data()
            while true {
                let d = out.availableData
                if d.isEmpty { break }
                buffer.append(d)
                while let nl = buffer.firstIndex(of: 10) { hear(Data(buffer[buffer.startIndex..<nl])); buffer = Data(buffer[(nl + 1)...]) }
                if buffer.count > 50_000_000 { break }
            }
            finish()
        }
        Thread.detachNewThread { [self] in
            while true { let d = err.availableData; if d.isEmpty { break }; lock.withLock { lastWords = String((lastWords + String(decoding: d, as: UTF8.self)).suffix(2000)) } }
        }
    }

    var isAlive: Bool { lock.withLock { !over } }

    func send(_ d: Data) { lock.lock(); defer { lock.unlock() }; try? input.fileHandleForWriting.write(contentsOf: d + [10]) }

    func ask(_ id: Int, _ d: Data, timeout: Double) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                let dead = lock.withLock { () -> Bool in if !over { waiting[id] = c }; return over }
                if dead { c.resume(throwing: gone()); return }
                send(d)
                if Task.isCancelled { settle(id, .failure(CancellationError())) }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.settle(id, .failure(ConnectorProblem.failed("It took too long to answer."))) }
            }
        } onCancel: {
            settle(id, .failure(CancellationError()))
            send(Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":\#(id)}}"#.utf8))
        }
    }

    private func settle(_ id: Int, _ r: Result<Data, Error>) { lock.withLock { waiting.removeValue(forKey: id) }?.resume(with: r) }

    private func hear(_ line: Data) {
        guard let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if let method = j["method"] as? String {
            // Its own questions: answer a ping, turn down the rest.
            guard let id = j["id"] else { return }
            let body: [String: Any] = method == "ping" ? ["jsonrpc": "2.0", "id": id, "result": [String: Any]()] : ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Not supported"]]
            if let d = try? JSONSerialization.data(withJSONObject: body) { send(d) }
        } else if let id = j["id"] as? Int { settle(id, .success(line)) }
    }

    private func gone() -> Error {
        let last = lock.withLock { lastWords }.split(separator: "\n").last.map { String($0.prefix(200)) } ?? ""
        return ConnectorProblem.failed("It stopped running." + (last.isEmpty ? "" : " \(last)"))
    }

    private func finish() {
        Thread.sleep(forTimeInterval: 0.05)
        let left = lock.withLock { () -> [CheckedContinuation<Data, Error>] in over = true; let w = Array(waiting.values); waiting = [:]; return w }
        for c in left { c.resume(throwing: gone()) }
        if process.isRunning { process.terminate() }
    }

    func close() {
        try? input.fileHandleForWriting.close()
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { if p.isRunning { p.terminate() } }
    }
}
