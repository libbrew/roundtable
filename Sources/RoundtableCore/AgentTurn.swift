import Foundation

public struct ToolRequest {
    public var tool: String
    public var detail: String
    /// The site a command wants to reach, when that's the question.
    public var host: String?
    /// A command asking to run outside the sandbox.
    public var outside = false
    /// A file or folder outside the project that an agent wants to look at.
    public var place: String?
    /// It acts on an account online.
    public var service = false

    public init(tool: String, detail: String, service: Bool = false) { self.tool = tool; self.detail = detail; self.service = service }

    /// What "always allow" would remember. Nil when it has to be asked every time.
    public var rememberKey: String? {
        if let host { return "\(tool):\(host)" }
        if tool == "Bash" || place != nil { return nil }
        guard service || ToolPolicy.isConnector(tool) else { return tool }
        return ToolPolicy.onlyLooks(tool) ? tool : nil
    }
}

public enum TurnEvent {
    case text(String)
    case tool(String)
    case status(String)
    /// What this agent really had to work with this turn, as Claude Code reported it.
    case tools(String)
}

public struct TurnResult {
    public var text: String
    public var sessionID: String?
}

public enum TurnError: LocalizedError {
    case cannotConnect, notSignedIn(String), lostSession, failed(String)
    public var errorDescription: String? {
        switch self {
        case .cannotConnect:
            if let g = ClaudeCLI.gateway() {
                return "Claude Code can't connect. Your Claude settings send requests to \(g), and it isn't answering. Start that gateway, or open Connection and switch to your Claude account."
            }
            return "Claude Code can't connect. Check your internet connection and try again."
        case .notSignedIn(let m): return "Claude Code needs you to sign in. Open Connection and choose Sign In.\n\n\(m)"
        case .lostSession: return "This agent's earlier session is no longer available."
        case .failed(let m): return m
        }
    }
}

/// One agent speaking once: a single `claude -p` run using the streaming JSON protocol.
public final class AgentTurn: @unchecked Sendable {
    public enum Access { case discuss, build, review }

    private let process = Process()
    private let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    private let writeLock = NSLock()
    private let errLock = NSLock()
    private var errText = ""
    private var finishLines: (() -> Void)?
    private let policy: ToolPolicy
    private var lastCommand = ""

    public init(cli: ClaudeCLI, folder: String, agent: Agent, systemPrompt: String, sessionID: String?, access: Access, readable: String? = nil,
                connectors: [String] = [], known: [String] = [], toolsOff: [String] = [], own: [String: Bool] = [:], settings: URL? = nil, shell: Bool = true) {
        var args = ["-p", "--output-format", "stream-json", "--input-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--permission-prompt-tool", "stdio",
                    "--append-system-prompt", systemPrompt]
        var flags = cli.settingFlags
        if let settings {
            // Later files win, so sign-ins made in Roundtable replace what's in Claude Code's own.
            if let i = flags.firstIndex(of: "--mcp-config") { flags.insert(settings.path, at: i + 2) } else { flags += ["--mcp-config", settings.path] }
        }
        args += flags
        var tools = ["Read", "Glob", "Grep", "WebSearch", "WebFetch", "ToolSearch"]
        if access != .discuss, shell { tools.append("Bash") }
        if access == .build { tools += ["Edit", "Write", "NotebookEdit"] }
        args += ["--permission-mode", access == .build ? "acceptEdits" : "manual", "--tools", tools.joined(separator: ","), "--settings", ToolPolicy.sandbox]
        let added = cli.addedTools.merging(own) { a, _ in a }
        policy = ToolPolicy(builtIn: tools, connectors: connectors, off: known.filter { !connectors.contains($0) }, added: added.keys.filter { !toolsOff.contains($0) },
                            services: added.filter(\.value).map(\.key),
                            folders: [folder] + (readable.map { [$0] } ?? []),
                            sandboxHolds: !ToolPolicy.sandboxChanged(folder: folder, home: cli.env["HOME"] ?? NSHomeDirectory()))
        let hidden = (connectors.isEmpty ? [] : policy.off) + toolsOff
        if !hidden.isEmpty { args += ["--disallowedTools", hidden.map(ToolPolicy.id).joined(separator: ",")] }
        if !agent.model.isEmpty { args += ["--model", agent.model] }
        if let readable { args += ["--add-dir", readable] }
        if let sessionID { args += ["--resume", sessionID] }
        process.executableURL = URL(fileURLWithPath: cli.path)
        process.arguments = args
        var env = cli.env
        env["ENABLE_CLAUDEAI_MCP_SERVERS"] = connectors.isEmpty ? "false" : "true"
        // Roundtable has its own memory, which the user can see. Claude Code's separate one would be out of sight.
        env["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] = "1"
        // With connectors on, wait for them, so an agent never starts with half its tools.
        if !connectors.isEmpty { env["MCP_CONNECTION_NONBLOCKING"] = "false" }
        process.environment = env
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
    }

    public func run(prompt: String, images: [[String: Any]] = [],
                    onEvent: @escaping @MainActor (TurnEvent) -> Void,
                    approve: @escaping @MainActor (ToolRequest) async -> Bool) async throws -> TurnResult {
        try await withTaskCancellationHandler {
            try await stream(prompt: prompt, images: images, onEvent: onEvent, approve: approve)
        } onCancel: { self.stop() }
    }

    private func stream(prompt: String, images: [[String: Any]],
                        onEvent: @escaping @MainActor (TurnEvent) -> Void,
                        approve: @escaping @MainActor (ToolRequest) async -> Bool) async throws -> TurnResult {
        try Task.checkCancellation()
        let lines = AsyncStream<Data> { c in
            self.finishLines = { c.finish() }
            let handle = stdout.fileHandleForReading
            Thread.detachNewThread {
                var buffer = Data()
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    buffer.append(chunk)
                    while let nl = buffer.firstIndex(of: 10) {
                        c.yield(Data(buffer[buffer.startIndex..<nl]))
                        buffer = Data(buffer[(nl + 1)...])
                    }
                }
                if !buffer.isEmpty { c.yield(buffer) }
                c.finish()
            }
        }
        let errHandle = stderr.fileHandleForReading
        Thread.detachNewThread {
            while true {
                let d = errHandle.availableData
                if d.isEmpty { break }
                self.errLock.lock()
                self.errText = String((self.errText + String(decoding: d, as: UTF8.self)).suffix(4000))
                self.errLock.unlock()
            }
        }
        do { try process.run() } catch { throw TurnError.failed("Couldn't start Claude Code: \(error.localizedDescription)") }
        if Task.isCancelled { stop() }
        // Every tool call has to pass our check first. Nothing is asked of the agent until that check is in place.
        send(["type": "control_request", "request_id": "guard", "request": ["subtype": "initialize", "hooks": ["PreToolUse": [["hookCallbackIds": ["guard"]]]]] as [String: Any]])
        let opening: [String: Any] = ["type": "user", "message": ["role": "user", "content": images.isEmpty ? prompt : images + [["type": "text", "text": prompt]]] as [String: Any]]

        var text = "", sessionID: String?, authFailed = false
        for await line in lines {
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = json["type"] as? String else { continue }
            if let s = json["session_id"] as? String { sessionID = s }
            let nested = json["parent_tool_use_id"] is String
            switch type {
            case "control_response":
                guard let r = json["response"] as? [String: Any], r["request_id"] as? String == "guard" else { break }
                guard r["subtype"] as? String == "success" else {
                    stop()
                    throw TurnError.failed("Claude Code didn't accept Roundtable's tool safety check, so nothing was run. Updating Claude Code may fix it.")
                }
                send(opening)
            case "system":
                if json["subtype"] as? String == "init" { await onEvent(.tools(summary(json))) }
                guard json["subtype"] as? String == "api_retry" else { break }
                let attempt = json["attempt"] as? Int ?? 1
                if json["error_status"] as? Int == nil, attempt >= 4 {
                    stop()
                    throw TurnError.cannotConnect
                }
                await onEvent(.status("Having trouble reaching Claude, retrying (\(attempt))"))
            case "stream_event" where !nested:
                guard let e = json["event"] as? [String: Any] else { break }
                switch e["type"] as? String {
                case "content_block_start":
                    if (e["content_block"] as? [String: Any])?["type"] as? String == "text", !text.isEmpty { text += "\n\n" }
                case "content_block_delta":
                    if let d = e["delta"] as? [String: Any], let t = d["text"] as? String {
                        text += t
                        await onEvent(.text(text))
                    }
                default: break
                }
            case "assistant" where !nested:
                if json["error"] as? String == "authentication_failed" { authFailed = true }
                let blocks = (json["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
                for b in blocks where b["type"] as? String == "tool_use" {
                    if b["name"] as? String == "Bash", let c = (b["input"] as? [String: Any])?["command"] as? String { lastCommand = c }
                    await onEvent(.tool(Self.describe(b["name"] as? String ?? "Tool", b["input"] as? [String: Any] ?? [:])))
                }
            case "control_request":
                if let blocked = answer(json, approve) { await onEvent(.tool("Blocked: \(Self.describe(blocked, [:]))")) }
            case "result":
                let final = json["result"] as? String ?? ""
                try? stdin.fileHandleForWriting.close()
                await waitForExit()
                if json["is_error"] as? Bool == true || (json["subtype"] as? String ?? "success") != "success" {
                    let errors = (json["errors"] as? [String] ?? []).joined(separator: "\n")
                    let why = [final, errors].first { !$0.isEmpty } ?? "Claude Code stopped with an error."
                    if authFailed { throw TurnError.notSignedIn(why) }
                    if why.contains("No conversation found") { throw TurnError.lostSession }
                    throw TurnError.failed(why)
                }
                return TurnResult(text: text.isEmpty ? final : text, sessionID: sessionID)
            default: break
            }
        }
        try Task.checkCancellation()
        await waitForExit()
        let err = errLock.withLock { errText }
        if err.contains("No conversation found") { throw TurnError.lostSession }
        throw TurnError.failed(err.isEmpty ? "Claude Code stopped before it finished." : err)
    }

    /// Answers Claude Code's questions. Returns the tool's name when our own check refused it.
    private func answer(_ json: [String: Any], _ approve: @escaping @MainActor (ToolRequest) async -> Bool) -> String? {
        guard let id = json["request_id"] as? String, let req = json["request"] as? [String: Any] else { return nil }
        func reply(_ body: [String: Any]) { send(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": body]]) }
        let no = "This tool is off in this chat."
        if req["subtype"] as? String == "hook_callback" {
            let name = (req["input"] as? [String: Any])?["tool_name"] as? String ?? ""
            if policy.allows(name) {
                let place = policy.outside(name, (req["input"] as? [String: Any])?["tool_input"] as? [String: Any] ?? [:])
                reply(place == nil ? [:] : ["hookSpecificOutput": ["hookEventName": "PreToolUse", "permissionDecision": "ask", "permissionDecisionReason": "Outside the project folder"]])
                return nil
            }
            reply(["hookSpecificOutput": ["hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": no]])
            return name
        }
        guard req["subtype"] as? String == "can_use_tool" else {
            send(["type": "control_response", "response": ["subtype": "error", "request_id": id, "error": "Not supported"]])
            return nil
        }
        let tool = req["tool_name"] as? String ?? "Tool"
        let input = req["input"] as? [String: Any] ?? [:]
        let network = tool == "SandboxNetworkAccess"
        guard network || policy.allows(tool) else { reply(["behavior": "deny", "message": no]); return tool }
        var request = ToolRequest(tool: tool, detail: network ? lastCommand : Self.fullDetail(tool, input))
        request.service = policy.isService(tool)
        if network { request.host = input["host"] as? String ?? "an unknown site" }
        if tool == "WebFetch" { request.host = (input["url"] as? String).flatMap { URL(string: $0)?.host } ?? "an unknown site" }
        request.outside = tool == "Bash" && input["dangerouslyDisableSandbox"] as? Bool == true
        // Claude Code asks about some long commands even though they stay in the sandbox. That needs no answer from the user.
        if tool == "Bash", !request.outside, policy.sandboxHolds { reply(["behavior": "allow", "updatedInput": input]); return nil }
        if let place = policy.outside(tool, input) { request.place = place; request.detail = place }
        Task {
            let ok = await approve(request)
            let body: [String: Any] = ok
                ? ["behavior": "allow", "updatedInput": input]
                : ["behavior": "deny", "message": "The user said no to this. Don't retry it; carry on another way or explain what you need."]
            self.send(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": body]])
        }
        return nil
    }

    /// "files, shell, web, Gmail"
    private func summary(_ start: [String: Any]) -> String {
        let tools = Set(start["tools"] as? [String] ?? [])
        var out: [String] = []
        if tools.contains("Read") { out.append(tools.contains("Write") ? "files" : "reading files") }
        if tools.contains("Bash") { out.append("shell") }
        if tools.contains("WebSearch") || tools.contains("WebFetch") { out.append("web") }
        for s in start["mcp_servers"] as? [[String: Any]] ?? [] {
            guard let n = s["name"] as? String, !["failed", "needs-auth", "disabled"].contains(s["status"] as? String ?? ""),
                  policy.allows(ToolPolicy.id(n) + "__") else { continue }
            out.append(n.replacingOccurrences(of: ToolPolicy.accountPrefix, with: ""))
        }
        return out.joined(separator: ", ")
    }

    private func send(_ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(10)
        writeLock.lock(); defer { writeLock.unlock() }
        try? stdin.fileHandleForWriting.write(contentsOf: data)
    }

    private func waitForExit() async {
        for _ in 0..<50 where process.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        if process.isRunning { stop() }
    }

    private func stop() {
        finishLines?()
        guard process.isRunning else { return }
        process.terminate()
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
    }

    /// One-line summary for the activity list.
    static func describe(_ tool: String, _ input: [String: Any]) -> String {
        func s(_ k: String) -> String { input[k] as? String ?? "" }
        func file() -> String { (s("file_path") as NSString).lastPathComponent }
        switch tool {
        case "Bash": return "Command: " + (s("description").isEmpty ? String(s("command").prefix(80)) : s("description"))
        case "Write": return "Write \(file())"
        case "Edit", "NotebookEdit": return "Edit \(file())"
        case "Read": return "Read \(file())"
        case "Glob", "Grep": return "Search for \(s("pattern"))"
        case "WebSearch": return "Search the web: \(s("query"))"
        case "WebFetch": return "Open \(s("url"))"
        case "ToolSearch": return "Look for a tool"
        default:
            let parts = tool.components(separatedBy: "__")
            return parts.count >= 3 ? "Use \(parts[1].replacingOccurrences(of: "claude_ai_", with: "").replacingOccurrences(of: "_", with: " ")): \(parts[2...].joined(separator: " "))" : "Use \(tool)"
        }
    }

    /// Everything the user needs to see before saying yes.
    static func fullDetail(_ tool: String, _ input: [String: Any]) -> String {
        if tool == "Bash", let c = input["command"] as? String { return c }
        if tool.hasPrefix("mcp__") {
            // "to: pat@example.com" reads better than JSON, and nothing is left out.
            return input.keys.sorted().map { k in
                let v = input[k]!
                if let s = v as? String { return "\(k): \(s)" }
                let d = try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
                return "\(k): \(d.map { String(decoding: $0, as: UTF8.self) } ?? "\(v)")"
            }.joined(separator: "\n")
        }
        let data = try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
