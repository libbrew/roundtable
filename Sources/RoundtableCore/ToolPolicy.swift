import Foundation

/// Which tools one agent may use on one turn. Anything not listed here is refused, whatever Claude Code happens to load.
struct ToolPolicy {
    let builtIn: [String]
    /// Claude account connectors turned on for this chat, such as "claude.ai Gmail".
    let connectors: [String]
    /// Connectors we know about but that are off here.
    let off: [String]
    /// Tools the user added in the Tools window.
    let added: [String]
    /// The ones among them that are services on the internet, where an action can't be taken back.
    var services: [String] = []
    /// Folders agents may look in freely. Anywhere else, the user is asked.
    var folders: [String] = []
    /// False when some settings file changes the sandbox. Then every unusual command is asked about.
    var sandboxHolds = false

    static func sandboxChanged(folder: String, home: String) -> Bool {
        let files = [folder + "/.claude/settings.json", folder + "/.claude/settings.local.json", home + "/.claude/settings.json",
                     "/Library/Application Support/ClaudeCode/managed-settings.json"]
        return files.contains { p in
            guard let d = FileManager.default.contents(atPath: p) else { return false }
            guard let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return true }
            return j["sandbox"] != nil
        }
    }

    static let accountPrefix = "claude.ai "

    static func id(_ server: String) -> String {
        "mcp__" + server.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? String($0) : "_" }.joined()
    }
    static func isConnector(_ tool: String) -> Bool { tool.hasPrefix("mcp__claude_ai_") }

    func allows(_ tool: String) -> Bool {
        if !tool.hasPrefix("mcp__") { return builtIn.contains(tool) }
        return (Self.isConnector(tool) ? connectors : added).contains { tool.hasPrefix(Self.id($0) + "__") }
    }

    /// True when a tool acts on an account somewhere online, not just on this Mac.
    func isService(_ tool: String) -> Bool { Self.isConnector(tool) || services.contains { tool.hasPrefix(Self.id($0) + "__") } }

    /// True for tools whose name says they only look: "get_page", "notion-search".
    static func onlyLooks(_ tool: String) -> Bool {
        let parts = tool.components(separatedBy: "__")
        guard parts.count >= 3 else { return false }
        let server = parts[1].lowercased()
        let words = parts[2...].joined(separator: "_").replacing(#/([a-z])([A-Z])/#) { "\($0.1)_\($0.2)" }.lowercased().split { "-_. ".contains($0) }.map(String.init)
        // Some services put their own name first.
        guard let verb = words.first(where: { !server.contains($0) }) else { return false }
        return ["get", "list", "search", "read", "find", "query"].contains(verb)
            && !words.contains { ["create", "update", "delete", "send", "remove", "write", "edit", "post", "publish", "pay", "execute", "run"].contains($0) }
    }

    /// The place a looking tool points at, when that's outside the chat's own folders.
    func outside(_ tool: String, _ input: [String: Any]) -> String? {
        guard ["Read", "Glob", "Grep"].contains(tool), let root = folders.first else { return nil }
        func real(_ p: String) -> String {
            let full = (p as NSString).expandingTildeInPath
            return URL(fileURLWithPath: full.hasPrefix("/") ? full : root + "/" + full).standardizedFileURL.resolvingSymlinksInPath().path
        }
        let home = folders.map(real)
        var places = ["file_path", "path"].compactMap { input[$0] as? String }
        // A search pattern can climb out too: "/etc/*", "~/x", "../secrets".
        for key in ["pattern", "glob"] where tool == "Glob" || key == "glob" {
            if let p = input[key] as? String, p.hasPrefix("/") || p.hasPrefix("~") || p.contains("..") {
                places.append(((input["path"] as? String).map { p.hasPrefix("/") || p.hasPrefix("~") ? p : $0 + "/" + p }) ?? p)
            }
        }
        return places.first { p in !home.contains { real(p) == $0 || real(p).hasPrefix($0 + "/") } }
    }

    static let secrets = ["~/.ssh", "~/.aws", "~/.gnupg", "~/.config/gh", "~/.config/gcloud", "~/.kube", "~/.docker/config.json", "~/.netrc", "~/.git-credentials",
                          "~/.claude.json", "~/.claude/.credentials.json", "~/Library/Keychains", "~/Library/Cookies", "~/Library/Mail", "~/Library/Messages",
                          "~/Library/Safari", "~/Library/Application Support/Google/Chrome", "~/Library/Application Support/Firefox",
                          "~/Library/Application Support/Roundtable/rooms", "~/Library/Application Support/Roundtable/memory.json", "~/Library/Application Support/Roundtable/connectors", "~/.codex", "~/.config/opencode"]

    /// Commands run without asking because they can't get out: writing stays in the project, and every site needs a yes.
    static let sandbox: String = {
        let s: [String: Any] = ["sandbox": ["enabled": true, "failIfUnavailable": true, "autoAllowBashIfSandboxed": true, "allowUnsandboxedCommands": true,
                                            "filesystem": ["denyRead": secrets], "network": ["allowedDomains": [String]()]] as [String: Any]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: s), as: UTF8.self)
    }()
}
