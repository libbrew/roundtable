import Foundation

public enum ConnectionMode: String, CaseIterable, Identifiable {
    /// Exactly what `claude` does in the user's terminal, custom gateway included.
    case claudeSettings
    /// Skips ~/.claude/settings.json, so a custom gateway there is not used.
    case account
    public var id: String { rawValue }
}

public struct CommandOutput {
    public var status: Int32
    public var out: String
    public var err: String
    public var ok: Bool { status == 0 }
}

/// Finds and launches the user's own Claude Code install.
public struct ClaudeCLI {
    public var path: String
    public var mode: ConnectionMode
    public var env: [String: String]

    public static func locate(custom: String? = nil) -> String? {
        if ProcessInfo.processInfo.environment["ROUNDTABLE_TEST_NO_CLAUDE"] == "1" { return nil }
        let home = NSHomeDirectory()
        var all = [custom ?? ""]
        all += ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
                "\(home)/.claude/local/claude", "\(home)/.npm-global/bin/claude"]
        all += shellPath.split(separator: ":").map { "\($0)/claude" }
        return all.first { !$0.isEmpty && FileManager.default.isExecutableFile(atPath: $0) }
    }

    public init?(mode: ConnectionMode, customPath: String? = nil) {
        guard let path = Self.locate(custom: customPath) else { return nil }
        self.path = path
        self.mode = mode
        var env = ProcessInfo.processInfo.environment
        // When started from inside another Claude session, don't borrow that session's identity.
        let nested = env["CLAUDECODE"] != nil
        for key in env.keys {
            if key.hasPrefix("CLAUDE"), nested { env[key] = nil }
            if key.hasPrefix("ANTHROPIC_"), nested || mode == .account { env[key] = nil }
        }
        env["PATH"] = Self.shellPath
        if let url = env["ROUNDTABLE_TEST_BASE_URL"] {
            env["ANTHROPIC_BASE_URL"] = url
            env["ANTHROPIC_AUTH_TOKEN"] = "local-test"
        }
        self.env = env
    }

    /// Apps opened from Finder get a bare PATH, so ask the login shell for the real one (node, npx, etc.).
    public static let shellPath: String = {
        let home = NSHomeDirectory()
        let base = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let got = runBlocking(shell, ["-ilc", "printf '<<P>>%s<<P>>' \"$PATH\""], env: nil, input: nil, timeout: 5)
        let parts = got.out.components(separatedBy: "<<P>>")
        return parts.count >= 3 && !parts[1].isEmpty ? parts[1] + ":" + base : base
    }()

    /// Address of a custom gateway in the user's Claude settings, if there is one.
    public static func gateway() -> String? {
        let url = URL(fileURLWithPath: NSHomeDirectory() + "/.claude/settings.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let env = json["env"] as? [String: Any],
              let base = env["ANTHROPIC_BASE_URL"] as? String,
              let parts = URLComponents(string: base), let host = parts.host,
              host != "api.anthropic.com" else { return nil }
        return parts.port.map { "\(host):\($0)" } ?? host
    }

    /// Skipping the user's settings also skips their connected tools, so hand those over separately.
    var settingFlags: [String] {
        guard mode == .account else { return [] }
        var flags = ["--setting-sources", "project,local"]
        let file = (env["HOME"] ?? NSHomeDirectory()) + "/.claude.json"
        if let data = FileManager.default.contents(atPath: file),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let servers = json["mcpServers"] as? [String: Any], !servers.isEmpty { flags += ["--mcp-config", file] }
        return flags
    }

    /// Names of the tools the user added themselves, and whether each is a service on the internet.
    public var addedTools: [String: Bool] {
        guard let data = FileManager.default.contents(atPath: (env["HOME"] ?? NSHomeDirectory()) + "/.claude.json"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return (json["mcpServers"] as? [String: [String: Any]] ?? [:]).mapValues { c in (c["url"] as? String).map { !AIService.local($0) } ?? false }
    }

    /// Connectors on the user's Claude account that are ready to use, such as "claude.ai Gmail".
    /// Asks Claude Code itself, without sending the model anything. Nil when it can't say.
    public func accountConnectors() async -> [String]? {
        var env = env
        env["MCP_CONNECTION_NONBLOCKING"] = "false"
        env["ENABLE_CLAUDEAI_MCP_SERVERS"] = "true"
        let args = ["-p", "--output-format", "stream-json", "--input-format", "stream-json", "--verbose", "--tools", "Read"]
            + (mode == .account ? ["--setting-sources", "project,local"] : [])
        let ask = ["initialize", "mcp_status"].map { "{\"type\":\"control_request\",\"request_id\":\"\($0)\",\"request\":{\"subtype\":\"\($0)\"}}\n" }.joined()
        let (path, ready) = (path, env)
        let r = await Task.detached { Self.runBlocking(path, args, env: ready, input: ask, timeout: 30) }.value
        for line in r.out.split(separator: "\n") {
            guard let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let o = j["response"] as? [String: Any],
                  o["request_id"] as? String == "mcp_status", let servers = (o["response"] as? [String: Any])?["mcpServers"] as? [[String: Any]] else { continue }
            return servers.filter { ["connected", "pending"].contains($0["status"] as? String ?? "") }
                .compactMap { $0["name"] as? String }.filter { $0.hasPrefix(ToolPolicy.accountPrefix) }.sorted()
        }
        return nil
    }

    /// Runs a short `claude` command such as `mcp list`.
    public func command(_ args: [String], input: String? = nil, timeout: Double = 60) async -> CommandOutput {
        let (path, env) = (path, env)
        return await Task.detached {
            Self.runBlocking(path, args, env: env, input: input, timeout: timeout)
        }.value
    }

    static func runBlocking(_ path: String, _ args: [String], env: [String: String]?, input: String?, timeout: Double) -> CommandOutput {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let env { p.environment = env }
        p.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        let (o, e, i) = (Pipe(), Pipe(), Pipe())
        p.standardOutput = o; p.standardError = e; p.standardInput = i
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return CommandOutput(status: -1, out: "", err: error.localizedDescription) }
        let box = Box()
        o.fileHandleForReading.readabilityHandler = { h in box.add(h.availableData, err: false) }
        e.fileHandleForReading.readabilityHandler = { h in box.add(h.availableData, err: true) }
        if let input { try? i.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
        try? i.fileHandleForWriting.close()
        var timedOut = false
        if done.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            p.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut { kill(p.processIdentifier, SIGKILL) }
        }
        Thread.sleep(forTimeInterval: 0.05) // let the last output arrive
        o.fileHandleForReading.readabilityHandler = nil
        e.fileHandleForReading.readabilityHandler = nil
        let (out, err) = box.strings()
        return CommandOutput(status: timedOut ? -2 : p.terminationStatus, out: out,
                             err: timedOut ? "Timed out after \(Int(timeout)) seconds. " + err : err)
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data(), err = Data()
        func add(_ d: Data, err isErr: Bool) {
            lock.lock(); defer { lock.unlock() }
            if isErr { err.append(d) } else { out.append(d) }
        }
        func strings() -> (String, String) {
            lock.lock(); defer { lock.unlock() }
            return (String(decoding: out, as: UTF8.self), String(decoding: err, as: UTF8.self))
        }
    }
}
