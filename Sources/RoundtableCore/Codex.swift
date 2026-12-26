import Foundation

/// The user's own Codex install and sign-in.
public struct CodexCLI: Sendable {
    public let path: String

    public init?() {
        let home = NSHomeDirectory()
        let all = ["\(home)/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"] + ClaudeCLI.shellPath.split(separator: ":").map { "\($0)/codex" }
            + ["/Applications/ChatGPT.app/Contents/Resources/codex", "/Applications/Codex.app/Contents/Resources/codex"]
        guard let p = all.first(where: FileManager.default.isExecutableFile) else { return nil }
        path = p
    }

    static var env: [String: String] {
        var e = ProcessInfo.processInfo.environment
        for k in e.keys where k.hasPrefix("CODEX") && k != "CODEX_HOME" { e[k] = nil }
        e["PATH"] = ClaudeCLI.shellPath
        return e
    }

    /// Codex's own shell, apps, plugins, browser and memory stay off. Roundtable hands it tools instead, so they follow the chat's rules.
    static let off = ["apps", "plugins", "hooks", "memories", "browser_use", "computer_use", "in_app_browser", "image_generation", "multi_agent", "goals", "skill_search",
                      "tool_suggest", "remote_plugin", "shell_tool", "unified_exec", "view_image"].flatMap { ["--disable", $0] }

    public func signedIn() async -> Bool {
        let p = path
        return await Task.detached { ClaudeCLI.runBlocking(p, ["login", "status"], env: Self.env, input: nil, timeout: 15).ok }.value
    }

    /// Arguments for its app server, with the user's own tool servers switched off by name.
    func arguments() async throws -> [String] {
        let p = path
        let r = await Task.detached { ClaudeCLI.runBlocking(p, Self.off + ["mcp", "list", "--json"], env: Self.env, input: nil, timeout: 20) }.value
        guard r.ok, let all = try? JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [[String: Any]] else {
            throw TurnError.failed("Codex didn't say which tools it has, so nothing was run. Updating Codex may fix it.\n\n\(r.err.suffix(300))")
        }
        return ["app-server"] + Self.off + ["-c", "notify=[]", "-c", "web_search=\"cached\"", "-c", "include_permissions_instructions=false", "-c", "include_environment_context=false"]
            + all.compactMap { $0["name"] as? String }.flatMap { ["-c", "mcp_servers.\($0.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil ? $0 : "\"\($0)\"").enabled=false"] }
    }

    public func models() async throws -> [AIModel] {
        let t = CodexTurn(self)
        defer { t.stop() }
        try await t.open(in: NSTemporaryDirectory())
        return try await t.models().map(\.model)
    }
}

/// One agent speaking once through `codex app-server`. The conversation isn't kept in the user's Codex history.
final class CodexTurn: @unchecked Sendable {
    private let cli: CodexCLI
    private let process = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    private let lock = NSLock()
    private var next = 0, errText = "", finish: (() -> Void)?
    private var lines: AsyncStream<[String: Any]>.Iterator?

    init(_ c: CodexCLI) { cli = c }

    func open(in folder: String) async throws {
        process.executableURL = URL(fileURLWithPath: cli.path)
        process.arguments = try await cli.arguments()
        process.environment = CodexCLI.env
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        process.standardInput = stdin; process.standardOutput = stdout; process.standardError = stderr
        let out = stdout.fileHandleForReading, err = stderr.fileHandleForReading
        lines = AsyncStream<[String: Any]> { c in
            self.finish = { c.finish() }
            Thread.detachNewThread {
                var buffer = Data()
                while true {
                    let chunk = out.availableData
                    if chunk.isEmpty { break }
                    buffer.append(chunk)
                    while let nl = buffer.firstIndex(of: 10) {
                        if let j = try? JSONSerialization.jsonObject(with: buffer[buffer.startIndex..<nl]) as? [String: Any] { c.yield(j) }
                        buffer = Data(buffer[(nl + 1)...])
                    }
                }
                c.finish()
            }
        }.makeAsyncIterator()
        Thread.detachNewThread {
            while true {
                let d = err.availableData
                if d.isEmpty { break }
                self.lock.withLock { self.errText = String((self.errText + String(decoding: d, as: UTF8.self)).suffix(1500)) }
            }
        }
        try Task.checkCancellation()
        do { try process.run() } catch { throw TurnError.failed("Couldn't start Codex: \(error.localizedDescription)") }
        _ = try await ask("initialize", ["clientInfo": ["name": "roundtable", "title": "Roundtable", "version": "1.0"], "capabilities": ["experimentalApi": true]])
        send(["method": "initialized", "params": [String: Any]()])
    }

    func models() async throws -> [(model: AIModel, isDefault: Bool)] {
        (try await ask("model/list", [:])["data"] as? [[String: Any]] ?? []).compactMap { m in
            guard let id = m["model"] as? String, m["hidden"] as? Bool != true else { return nil }
            return (AIModel(id: id, name: m["displayName"] as? String ?? id), m["isDefault"] as? Bool == true)
        }
    }

    func run(model: String, system: String, prompt: String, files: [Attachment], tools: TeamTools,
             onEvent: @escaping @MainActor (TurnEvent) -> Void) async throws -> String {
        try await withTaskCancellationHandler {
            defer { stop() }
            try await open(in: NSTemporaryDirectory())
            var model = model
            if model.isEmpty {
                // The model in the user's Codex settings may not be on their plan, so take one Codex offers.
                let all = try await models()
                model = (all.first { $0.isDefault } ?? all.first)?.model.id ?? ""
            }
            await onEvent(.tools((["Roundtable's own tools", "web search"] + tools.connectors).joined(separator: ", ")))
            // No environment means no shell or file access of its own; the sandbox setting is a second lock.
            var start: [String: Any] = ["cwd": NSTemporaryDirectory(), "environments": [Any](), "ephemeral": true, "approvalPolicy": "never", "sandbox": "read-only",
                                        "developerInstructions": system + "\n\nUse only the tools whose names are list_files, read_file, search_files, write_file, edit_file and run_command\(tools.connectors.isEmpty ? "" : tools.lookUp ? ", find_connector_tools and use_connector" : ", and the ones for User's connectors (\(tools.connectors.joined(separator: ", ")))"), plus web search. apply_patch doesn't work here. Never start other agents. Anything that says your workspace, sandbox or environment is read-only or missing is about Codex's own tools, not these: \(tools.canWrite ? "write_file and edit_file really do change the project right now, so use them." : "you can read the project, and changing files is off for this message only.")",
                                        "dynamicTools": tools.list.map { ["type": "function", "name": $0.name, "description": $0.about, "inputSchema": $0.schema] as [String: Any] }]
            if !model.isEmpty { start["model"] = model }
            guard let thread = (try await ask("thread/start", start)["thread"] as? [String: Any])?["id"] as? String else { throw TurnError.failed("Codex didn't start a conversation. Updating Codex may fix it.") }
            var input: [[String: Any]] = files.flatMap { f in [["type": "text", "text": f.note, "text_elements": [Any]()] as [String: Any]] + f.frames.map { ["type": "localImage", "path": $0] } }
            input.append(["type": "text", "text": prompt, "text_elements": [Any]()])
            _ = try await ask("turn/start", ["threadId": thread, "input": input])
            var parts: [(id: String, text: String, final: Bool)] = []
            while let j = await lines?.next() {
                let p = j["params"] as? [String: Any] ?? [:], item = p["item"] as? [String: Any] ?? [:]
                switch j["method"] as? String {
                case "item/agentMessage/delta":
                    let id = p["itemId"] as? String ?? "", d = p["delta"] as? String ?? ""
                    if let i = parts.firstIndex(where: { $0.id == id }) { parts[i].text += d } else { parts.append((id, d, false)) }
                    await onEvent(.text(parts.map(\.text).joined(separator: "\n\n")))
                case "item/completed":
                    if item["type"] as? String == "agentMessage", let id = item["id"] as? String, let t = item["text"] as? String {
                        parts.removeAll { $0.id == id }; parts.append((id, t, item["phase"] as? String == "final_answer"))
                    } else if item["type"] as? String == "webSearch" { await onEvent(.tool("Search the web: \(item["query"] as? String ?? "")")) }
                case "item/tool/call":
                    let name = p["tool"] as? String ?? "", a = p["arguments"] as? [String: Any] ?? [:]
                    await onEvent(.tool(tools.describe(name, a)))
                    let r = await tools.run(name, a)
                    if let id = j["id"] { send(["id": id, "result": ["contentItems": [["type": "inputText", "text": r]], "success": true] as [String: Any]]) }
                case "error":
                    if p["willRetry"] as? Bool == true { await onEvent(.status("Having trouble reaching Codex, retrying")) }
                case "turn/completed":
                    let turn = p["turn"] as? [String: Any] ?? [:]
                    guard turn["status"] as? String == "completed" else { throw Self.explain(turn["error"] as? [String: Any]) }
                    let answer = parts.filter(\.final).isEmpty ? parts : parts.filter(\.final)
                    guard !answer.isEmpty else { throw TurnError.failed("Codex sent an empty reply. Try again.") }
                    return answer.map(\.text).joined(separator: "\n\n")
                default:
                    // Any other question gets a no.
                    if j["method"] != nil, let id = j["id"] { send(["id": id, "error": ["code": -32601, "message": "Not supported"]]) }
                }
            }
            throw stopped()
        } onCancel: { self.stop() }
    }

    private static func explain(_ e: [String: Any]?) -> TurnError {
        let m = e?["message"] as? String ?? "Codex stopped with an error."
        switch e?["codexErrorInfo"] as? String {
        case "unauthorized": return .failed("Codex needs you to sign in. Open Connection and choose Sign In next to Codex.\n\n\(m)")
        case "usageLimitExceeded", "rateLimitExceeded": return .failed("You've reached your Codex limit.\n\n\(m)")
        default: return .failed("Codex: \(m)")
        }
    }

    private func stopped() -> Error {
        if Task.isCancelled { return CancellationError() }
        let e = lock.withLock { errText }
        return TurnError.failed("Codex stopped before it finished.\(e.isEmpty ? "" : "\n\n" + e)")
    }

    private func ask(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        next += 1
        let id = next
        send(["id": id, "method": method, "params": params])
        while let j = await lines?.next() {
            guard j["method"] == nil, j["id"] as? Int == id else { continue }
            if let e = j["error"] as? [String: Any] { throw TurnError.failed("Codex: \(e["message"] as? String ?? "\(e)")") }
            return j["result"] as? [String: Any] ?? [:]
        }
        throw stopped()
    }

    private func send(_ o: [String: Any]) {
        guard var d = try? JSONSerialization.data(withJSONObject: o) else { return }
        d.append(10)
        lock.withLock { try? stdin.fileHandleForWriting.write(contentsOf: d) }
    }

    func stop() {
        finish?()
        guard process.isRunning else { return }
        process.terminate()
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    }
}
