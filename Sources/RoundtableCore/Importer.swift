import Foundation

/// A connector (MCP server) set up in another app on this Mac.
public struct FoundTool: Identifiable, Sendable {
    public let name: String
    /// The apps it was found in, such as "Codex".
    public var sources: [String]
    /// What it runs or where it connects, without anything that could be a key.
    public let about: String
    /// In the form `claude mcp add-json` takes. Can hold keys, so it's never shown.
    public let json: String
    /// Why it can't be brought over, in plain words.
    public let issue: String?
    public let isRemote: Bool
    /// Says whether two entries are really the same thing.
    let same: String
    public var id: String { name }
}

/// Looks through the settings of other AI apps for connectors. Only reads; nothing is added until the user says so.
public enum Importer {
    struct Place { let app: String, file: String, keys: [[String]] }

    static let places: [Place] = [
        .init(app: "Claude app", file: "Library/Application Support/Claude/claude_desktop_config.json", keys: [["mcpServers"]]),
        // OpenCode has kept them in both of these places.
        .init(app: "OpenCode", file: ".config/opencode/opencode.json", keys: [["mcp", "servers"], ["mcp"]]),
        .init(app: "OpenCode", file: ".config/opencode/opencode.jsonc", keys: [["mcp", "servers"], ["mcp"]]),
        .init(app: "Cursor", file: ".cursor/mcp.json", keys: [["mcpServers"]]),
        .init(app: "VS Code", file: "Library/Application Support/Code/User/mcp.json", keys: [["servers"]]),
        .init(app: "VS Code", file: "Library/Application Support/Code/User/settings.json", keys: [["mcp", "servers"]]),
        .init(app: "VS Code Insiders", file: "Library/Application Support/Code - Insiders/User/mcp.json", keys: [["servers"]]),
        .init(app: "Cline", file: "Library/Application Support/Code/User/globalStorage/saoudrizwan.claude-dev/settings/cline_mcp_settings.json", keys: [["mcpServers"]]),
        .init(app: "Windsurf", file: ".codeium/windsurf/mcp_config.json", keys: [["mcpServers"]]),
        .init(app: "Gemini", file: ".gemini/settings.json", keys: [["mcpServers"]]),
        .init(app: "Antigravity", file: ".gemini/antigravity/mcp_config.json", keys: [["mcpServers"]]),
        .init(app: "Copilot", file: ".copilot/mcp-config.json", keys: [["mcpServers"]]),
        .init(app: "Zed", file: ".config/zed/settings.json", keys: [["context_servers"]]),
        .init(app: "LM Studio", file: ".lmstudio/mcp.json", keys: [["mcpServers"]]),
        .init(app: "Kiro", file: ".kiro/settings/mcp.json", keys: [["mcpServers"]]),
        .init(app: "Factory", file: ".factory/mcp.json", keys: [["mcpServers"]]),
    ]
    /// The apps it knows, for the user to read.
    public static let apps: [String] = ["Codex"] + places.map(\.app).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }

    public static func find(home: String = NSHomeDirectory()) -> [FoundTool] {
        var all: [FoundTool] = [], mine = Set<String>(), mineNames = Set<String>()
        // What Claude Code already has is what Roundtable already has.
        let own = object(home + "/.claude.json")
        for (n, c) in own?["mcpServers"] as? [String: Any] ?? [:] {
            mineNames.insert(n.lowercased())
            if let t = tool(n, c as? [String: Any] ?? [:], "", home) { mine.insert(t.same) }
        }
        func add(_ name: String, _ config: [String: Any], _ app: String, base: String? = nil) {
            guard let t = tool(name, config, app, home, base: base), !mine.contains(t.same), !mineNames.contains(t.name.lowercased()) else { return }
            if let i = all.firstIndex(where: { $0.same == t.same || $0.name.lowercased() == t.name.lowercased() }) {
                // The same connector in two apps is listed once, in whichever form works.
                let sources = all[i].sources.contains(app) ? all[i].sources : all[i].sources + [app]
                if (all[i].issue != nil && t.issue == nil) || (!all[i].isRemote && t.isRemote && t.issue == nil) { all[i] = t }
                all[i].sources = sources
            } else { all.append(t) }
        }
        for p in places {
            guard let root = object(home + "/" + p.file) else { continue }
            for path in p.keys {
                var at: Any? = root
                for k in path { at = (at as? [String: Any])?[k] }
                guard let servers = at as? [String: Any] else { continue }
                for (n, c) in servers.sorted(by: { $0.key < $1.key }) { if let c = c as? [String: Any] { add(n, c, p.app) } }
                if path.count > 1 { break }
            }
        }
        for (_, v) in (own?["projects"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            for (n, c) in (v as? [String: Any])?["mcpServers"] as? [String: Any] ?? [:] { if let c = c as? [String: Any] { add(n, c, "Claude Code") } }
        }
        extensions(home, add)
        codex(home).forEach { add($0.0, $0.1, "Codex") }
        return all.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Add-ons installed in the Claude app with one click.
    private static func extensions(_ home: String, _ add: (String, [String: Any], String, String?) -> Void) {
        let root = home + "/Library/Application Support/Claude/Claude Extensions"
        for d in ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted() {
            guard let m = object("\(root)/\(d)/manifest.json"), let name = m["name"] as? String,
                  let c = (m["server"] as? [String: Any])?["mcp_config"] as? [String: Any] else { continue }
            if object(home + "/Library/Application Support/Claude/Claude Extensions Settings/\(d).json")?["isEnabled"] as? Bool == false { continue }
            add(name, c, "Claude app", "\(root)/\(d)")
        }
    }

    /// Codex keeps its settings in TOML, so Codex itself is asked.
    private static func codex(_ home: String) -> [(String, [String: Any])] {
        guard FileManager.default.fileExists(atPath: home + "/.codex/config.toml"), let cli = CodexCLI() else { return [] }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ClaudeCLI.shellPath; env["HOME"] = home
        let r = ClaudeCLI.runBlocking(cli.path, CodexCLI.off + ["mcp", "list", "--json"], env: env, input: nil, timeout: 15)
        guard let list = try? JSONSerialization.jsonObject(with: Data(r.out.utf8)) as? [[String: Any]] else { return [] }
        return list.compactMap { s in
            guard let n = s["name"] as? String, s["enabled"] as? Bool != false, var t = s["transport"] as? [String: Any] else { return nil }
            // Codex's own inner workings, not something the user connected.
            if let c = t["command"] as? String, c.contains("/ChatGPT.app/") || c.contains("/Codex.app/") { return nil }
            if let h = t["http_headers"] as? [String: Any] { t["headers"] = h }
            for k in ["bearer_token_env_var"] { if let v = t[k] as? String { t["needs"] = [v] } }
            let vars = (t["env_http_headers"] as? [String: String]).map { Array($0.values) } ?? []
            if !vars.isEmpty { t["needs"] = (t["needs"] as? [String] ?? []) + vars }
            return (n, t)
        }
    }

    /// Turns any of the formats above into Claude Code's.
    static func tool(_ rawName: String, _ c: [String: Any], _ app: String, _ home: String, base: String? = nil) -> FoundTool? {
        if c["disabled"] as? Bool == true || c["enabled"] as? Bool == false { return nil }
        let name = String(rawName.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "-" }.prefix(60)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard !name.isEmpty else { return nil }
        var missing = Set(c["needs"] as? [String] ?? []), blocked = false
        func fill(_ s: String) -> String {
            var s = s.replacingOccurrences(of: "${userHome}", with: home).replacingOccurrences(of: "${HOME}", with: home).replacingOccurrences(of: "${/}", with: "/")
            if let base { s = s.replacingOccurrences(of: "${__dirname}", with: base) }
            for m in s.matches(of: #/\$?\{env:([A-Za-z_][A-Za-z0-9_]*)\}/#) { missing.insert(String(m.1)) }
            if s.contains("${input:") || s.contains("{file:") || s.contains("${workspaceFolder") || s.contains("${user_config.") { blocked = true }
            else { for m in s.matches(of: #/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/#) { missing.insert(String(m.1)) } }
            return s
        }
        func map(_ v: Any?) -> [String: String] { (v as? [String: Any] ?? [:]).compactMapValues { $0 is NSNull ? nil : fill($0 as? String ?? "\($0)") } }

        var out: [String: Any], about: String, same: String, remote = false
        if let u = (c["url"] ?? c["httpUrl"] ?? c["serverUrl"] ?? c["uri"]) as? String {
            let url = fill(u)
            guard let host = URL(string: url)?.host, url.hasPrefix("https://") || url.hasPrefix("http://") else { return nil }
            let sse = c["httpUrl"] == nil && ((c["type"] as? String) == "sse" || URL(string: url)?.path.hasSuffix("/sse") == true)
            out = ["type": sse ? "sse" : "http", "url": url]
            let h = map(c["headers"]); if !h.isEmpty { out["headers"] = h }
            about = AIService.local(url) ? "Connects to an app on this Mac" : "Connects to \(host)"
            same = url.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased(); remote = true
        } else {
            // One string, one list, or (in older Zed settings) an object.
            var line: [String] = []
            if let l = c["command"] as? [String] { line = l }
            else if let s = c["command"] as? String { line = [s] + (c["args"] as? [String] ?? []) }
            else if let o = c["command"] as? [String: Any], let s = o["path"] as? String { line = [s] + (o["args"] as? [String] ?? []) }
            line = line.map(fill)
            guard let first = line.first, !first.isEmpty else { return nil }
            line[0] = (first as NSString).expandingTildeInPath
            same = line.joined(separator: "\u{1}")
            let program = (line[0] as NSString).lastPathComponent
            // Only the package or script is named; the rest of a command can hold keys.
            let what = ["npx", "uvx", "bunx", "pnpm", "node", "python", "python3", "docker"].contains(program) ? line.dropFirst().first { !$0.hasPrefix("-") && !["dlx", "run", "exec"].contains($0) } : nil
            about = "Runs \(program)" + (what.map { " " + (($0.hasPrefix("/") ? ($0 as NSString).lastPathComponent : $0)).prefix(60) } ?? "")
            if let dir = (c["cwd"] as? String).map(fill), !dir.isEmpty, dir != "." {
                line = ["/bin/zsh", "-c", "cd \"$1\" && shift && exec \"$@\"", "zsh", (dir as NSString).expandingTildeInPath] + line
            }
            out = ["type": "stdio", "command": line[0], "args": Array(line.dropFirst())]
            let e = map(c["env"] ?? c["environment"]); if !e.isEmpty { out["env"] = e }
        }
        var issue: String?
        if blocked { issue = "It asks \(app) for settings that can't be copied. Add it again below." }
        else if !missing.isEmpty { issue = "It needs \(missing.sorted().joined(separator: ", ")) from your terminal, which Roundtable can't see." }
        guard let d = try? JSONSerialization.data(withJSONObject: out, options: .withoutEscapingSlashes) else { return nil }
        return FoundTool(name: name, sources: [app], about: about, json: String(decoding: d, as: UTF8.self), issue: issue, isRemote: remote, same: same)
    }

    /// Reads JSON that may have comments and trailing commas, as several of these apps allow.
    static func object(_ path: String) -> [String: Any]? {
        guard let d = FileManager.default.contents(atPath: path), d.count < 20_000_000 else { return nil }
        if let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { return j }
        return (try? JSONSerialization.jsonObject(with: Data(plain([UInt8](d))))) as? [String: Any]
    }

    static func plain(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [], i = 0, text = false
        while i < b.count {
            let c = b[i], next = i + 1 < b.count ? b[i + 1] : 0
            if text {
                out.append(c)
                if c == 0x5C, i + 1 < b.count { out.append(next); i += 1 } else if c == 0x22 { text = false }
            } else if c == 0x22 { text = true; out.append(c) }
            else if c == 0x2F, next == 0x2F { while i < b.count, b[i] != 0x0A { i += 1 }; continue }
            else if c == 0x2F, next == 0x2A { i += 2; while i + 1 < b.count, !(b[i] == 0x2A && b[i + 1] == 0x2F) { i += 1 }; i += 1 }
            else if c == 0x7D || c == 0x5D {
                while let l = out.last, [0x20, 0x09, 0x0A, 0x0D].contains(l) { out.removeLast() }
                if out.last == 0x2C { out.removeLast() }
                out.append(c)
            } else { out.append(c) }
            i += 1
        }
        return out
    }
}
