import Foundation

/// The tools Roundtable itself gives to agents that don't run on Claude Code. Every call is checked here, whatever the model says.
final class TeamTools: @unchecked Sendable {
    private let folder: String, access: AgentTurn.Access, shell: Bool
    private let connected: [String: ConnectorTool], order: [String], services: Set<String>
    private let call: (ConnectorTool, [String: Any]) async -> String
    /// True when there are too many connector tools to show at once, or the AI couldn't take them. Then it looks them up.
    private(set) var lookUp: Bool
    private let policy: ToolPolicy
    private let approve: @MainActor (ToolRequest) async -> Bool
    static let refusedByUser = "The user said no to this. Don't retry it; carry on another way or explain what you need."

    init(folder: String, readable: String?, access: AgentTurn.Access, shell: Bool, connected tools: [ConnectorTool] = [], services: [String] = [], budget: Int = 24_000,
         call: @escaping (ConnectorTool, [String: Any]) async -> String = { _, _ in "" }, approve: @escaping @MainActor (ToolRequest) async -> Bool) {
        self.folder = folder; self.access = access; self.shell = shell; self.approve = approve
        self.call = call; self.services = Set(services)
        var named: [String: ConnectorTool] = [:], order: [String] = []
        for t in tools {
            // AIs only take short names made of plain letters.
            let base = String("\(t.connector)__\(t.name)".map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" }.prefix(60))
            var n = base, i = 2
            while named[n] != nil { n = base + "_\(i)"; i += 1 }
            named[n] = t; order.append(n)
        }
        connected = named; self.order = order
        lookUp = tools.reduce(0) { $0 + $1.about.count + Self.text($1.schema).count + 60 } > budget
        policy = ToolPolicy(builtIn: [], connectors: [], off: [], added: [], folders: [folder] + (readable.map { [$0] } ?? []))
    }

    var canWrite: Bool { access == .build }

    var list: [(name: String, about: String, schema: [String: Any])] {
        func schema(_ p: [(String, String, String)], _ need: [String]) -> [String: Any] {
            ["type": "object", "properties": Dictionary(uniqueKeysWithValues: p.map { ($0.0, ["type": $0.1, "description": $0.2]) }), "required": need]
        }
        var t: [(name: String, about: String, schema: [String: Any])] = [
            ("list_files", "List the files in the project folder.", schema([("path", "string", "A folder inside the project. Leave out for everything.")], [])),
            ("read_file", "Read a text file.", schema([("path", "string", "Path from the project folder"), ("from_line", "integer", "First line to read, for long files")], ["path"])),
            ("search_files", "Find lines containing some text, in all project files.", schema([("text", "string", "Text to look for, ignoring case")], ["text"])),
        ]
        if access == .build {
            t.append(("write_file", "Create a file, or replace a whole one.", schema([("path", "string", "Path from the project folder"), ("content", "string", "The complete content")], ["path", "content"])))
            t.append(("edit_file", "Replace one piece of text in a file. The old text must appear exactly once.", schema([("path", "string", "Path from the project folder"), ("old_text", "string", "Exact text to replace"), ("new_text", "string", "What to put there")], ["path", "old_text", "new_text"])))
        }
        if access != .discuss, shell {
            t.append(("run_command", "Run a zsh command in the project folder. It's sandboxed: no internet, and it can only write inside the project and $TMPDIR. It stops after 2 minutes, and anything left running in the background is stopped too.",
                      schema([("command", "string", "The command"), ("outside_sandbox", "boolean", "Only when it truly can't work in the sandbox. The user is asked first.")], ["command"])))
        }
        if lookUp {
            t.append(("find_connector_tools", "Look up what User's connectors can do. They are: \(connectors.joined(separator: ", ")).",
                      schema([("words", "string", "What you want to do, such as \"create issue\""), ("connector", "string", "Only look in this one")], ["words"])))
            t.append(("use_connector", "Use a tool you found with find_connector_tools.",
                      ["type": "object", "properties": ["tool": ["type": "string", "description": "The tool's exact name"], "input": ["type": "object", "description": "What the tool needs, as find_connector_tools described it"]], "required": ["tool", "input"]]))
        } else {
            for n in order { let c = connected[n]!; t.append((n, "\(c.connector): \(c.about)", Self.tidy(c.schema))) }
        }
        return t
    }

    var connectors: [String] { order.reduce(into: []) { let c = connected[$1]!.connector; if !$0.contains(c) { $0.append(c) } } }
    /// Some AIs refuse a list with unusual tools in it. The two plain ones always work. False if that was already tried.
    func simplify() -> Bool { if lookUp || connected.isEmpty { return false }; lookUp = true; return true }

    private static func text(_ o: Any) -> String { (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? "{}" }

    /// Keeps the parts of a tool's description that every AI understands.
    static func tidy(_ s: [String: Any]) -> [String: Any] {
        func clean(_ v: [String: Any], _ depth: Int) -> [String: Any] {
            var o: [String: Any] = [:]
            for k in ["type", "description", "enum", "required", "minimum", "maximum"] { if let x = v[k] { o[k] = x } }
            // "string or nothing" is just an optional string.
            if let many = o["type"] as? [String] { o["type"] = many.first { $0 != "null" } ?? "string" }
            if o["type"] == nil, let any = (v["anyOf"] ?? v["oneOf"]) as? [[String: Any]], let first = any.first(where: { $0["type"] as? String != "null" }), depth < 8 {
                o = clean(first, depth + 1).merging(o) { $1 }
            }
            if let p = v["properties"] as? [String: Any], depth < 8 { o["properties"] = p.compactMapValues { ($0 as? [String: Any]).map { clean($0, depth + 1) } }; o["type"] = "object" }
            if let i = v["items"] as? [String: Any], depth < 8 { o["items"] = clean(i, depth + 1) }
            if o["type"] as? String == "array", o["items"] == nil { o["items"] = ["type": "string"] }
            if o["type"] == nil { o["type"] = depth == 0 ? "object" : "string" }
            return o
        }
        var o = clean(s, 0); if o["properties"] == nil { o["properties"] = [String: Any]() }
        return o
    }

    private func find(_ words: String, in connector: String) -> String {
        let want = words.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let ranked = order.filter { connector.isEmpty || connected[$0]!.connector.lowercased().contains(connector.lowercased()) }.map { n -> (String, Int) in
            let c = connected[n]!, name = n.lowercased(), about = c.about.lowercased()
            return (n, want.reduce(0) { $0 + (name.contains($1) ? 3 : 0) + (about.contains($1) ? 1 : 0) })
        }.sorted { $0.1 > $1.1 }
        let best = ranked.filter { $0.1 > 0 }.prefix(6)
        if best.isEmpty { return "Nothing matches. These exist: " + ranked.prefix(80).map(\.0).joined(separator: ", ") }
        return best.map { "\($0.0)\n\(connected[$0.0]!.about.prefix(400))\nInput: \(Self.text(Self.tidy(connected[$0.0]!.schema)).prefix(2500))" }.joined(separator: "\n\n")
    }

    private func use(_ name: String, _ input: [String: Any]) async -> String {
        guard let t = connected[name] else { return "There's no tool called \(name). Look it up first." }
        guard await approve(ToolRequest(tool: t.full, detail: AgentTurn.fullDetail(t.full, input), service: services.contains(t.connector))) else { return Self.refusedByUser }
        if Task.isCancelled { return "Stopped." }
        return await call(t, input)
    }

    /// One line for the activity list, worded like Claude Code's.
    func describe(_ name: String, _ a: [String: Any]) -> String {
        func s(_ k: String) -> String { a[k] as? String ?? "" }
        if let t = connected[name == "use_connector" ? s("tool") : name] { return AgentTurn.describe(t.full, [:]) }
        if name == "find_connector_tools" { return "Look for a tool" }
        let file = (s("path") as NSString).lastPathComponent
        switch name {
        case "list_files": return "Search for *"
        case "read_file": return "Read \(file)"
        case "search_files": return "Search for \(s("text"))"
        case "write_file": return "Write \(file)"
        case "edit_file": return "Edit \(file)"
        case "run_command": return "Command: " + s("command").prefix(80)
        default: return "Blocked: \(name)"
        }
    }

    func run(_ name: String, _ a: [String: Any]) async -> String {
        if connected[name] != nil { return await use(name, a) }
        guard list.contains(where: { $0.name == name }) else { return "This tool is off right now." }
        func s(_ k: String) -> String { a[k] as? String ?? "" }
        switch name {
        case "find_connector_tools": return find(s("words"), in: s("connector"))
        case "use_connector":
            // Some models send the input as text.
            let input = a["input"] as? [String: Any] ?? (a["input"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
            return await use(s("tool"), input)
        case "list_files", "read_file":
            let path = s("path").isEmpty ? "." : s("path")
            let request = name == "read_file" ? "Read" : "Glob"
            if let place = policy.outside(request, ["path": path]) {
                var r = ToolRequest(tool: request, detail: place); r.place = place
                guard await approve(r) else { return Self.refusedByUser }
            }
            return name == "read_file" ? read(full(path), from: a["from_line"] as? Int ?? 1) : files(path)
        case "search_files": return search(s("text"))
        case "write_file": return write(s("path")) { _ in a["content"] as? String }
        case "edit_file":
            var why = ""
            let done = write(s("path")) { old in
                let parts = (old ?? "").components(separatedBy: s("old_text"))
                if s("old_text").isEmpty || parts.count != 2 { why = parts.count > 2 ? "The old text appears \(parts.count - 1) times. Include more around it." : "The old text isn't in that file. Read the file again."; return nil }
                return parts.joined(separator: s("new_text"))
            }
            return why.isEmpty ? done : why
        case "run_command":
            let outside = a["outside_sandbox"] as? Bool == true, command = s("command")
            guard !command.isEmpty else { return "There was no command." }
            if outside {
                var r = ToolRequest(tool: "Bash", detail: command); r.outside = true
                guard await approve(r) else { return Self.refusedByUser }
            }
            return await Self.command(command, in: folder, sandboxed: !outside)
        default: return "This tool is off right now."
        }
    }

    private func full(_ p: String) -> String {
        let t = (p as NSString).expandingTildeInPath
        return t.hasPrefix("/") ? t : folder + "/" + t
    }

    private func files(_ dir: String) -> String {
        let all = ProjectFiles.list(full(dir)).map { dir == "." ? $0.path : (dir.hasSuffix("/") ? dir : dir + "/") + $0.path }
        return all.isEmpty ? "No files there." : all.prefix(400).joined(separator: "\n") + (all.count > 400 ? "\n… and \(all.count - 400) more" : "")
    }

    private func read(_ path: String, from: Int) -> String {
        guard let d = FileManager.default.contents(atPath: path) else { return "There's no such file." }
        guard d.count < 5_000_000, !d.contains(0), let text = String(data: d, encoding: .utf8) else { return "That isn't a text file." }
        let lines = text.components(separatedBy: "\n"), start = max(1, from)
        guard start <= lines.count else { return "The file has only \(lines.count) lines." }
        var out = "", n = start
        for l in lines[(start - 1)...] {
            if out.count + l.count > 24_000 {
                if out.isEmpty { out = String(l.prefix(24_000)); n += 1 }
                return out + "\n… cut here. Continue with from_line \(n) of \(lines.count)."
            }
            out += l + "\n"; n += 1
        }
        return out
    }

    private func search(_ text: String) -> String {
        guard !text.isEmpty else { return "There was nothing to look for." }
        var hits: [String] = []
        for f in ProjectFiles.list(folder) {
            // Goes through links only when they stay in the project.
            guard policy.outside("Read", ["path": f.path]) == nil, let t = ProjectFiles.text(folder, f.path) else { continue }
            for (i, l) in t.components(separatedBy: "\n").enumerated() where l.localizedCaseInsensitiveContains(text) {
                hits.append("\(f.path):\(i + 1): \(l.trimmingCharacters(in: .whitespaces).prefix(200))")
                if hits.count == 80 { return hits.joined(separator: "\n") + "\n… and more" }
            }
        }
        return hits.isEmpty ? "Not found." : hits.joined(separator: "\n")
    }

    /// Where a path really leads, following links in whatever part of it exists.
    static func real(_ path: String) -> String {
        var rest: [String] = [], p = URL(fileURLWithPath: path).standardizedFileURL.path
        while true {
            if let r = realpath(p, nil) { defer { free(r) }; return ([String(cString: r)] + rest.reversed()).joined(separator: "/") }
            // A link that leads nowhere yet would still be written through.
            if let to = try? FileManager.default.destinationOfSymbolicLink(atPath: p) { p = to.hasPrefix("/") ? to : (p as NSString).deletingLastPathComponent + "/" + to; continue }
            if p == "/" || p.isEmpty { return path }
            rest.append((p as NSString).lastPathComponent); p = (p as NSString).deletingLastPathComponent
        }
    }

    /// Files that could loosen another agent's limits or run something later.
    static let guarded = #"/\.(claude|codex|agents|vscode)(/|$)|/\.git/(hooks|config)(/|$)|/\.mcp\.json$"#

    private func write(_ path: String, _ change: (String?) -> String?) -> String {
        guard !path.isEmpty else { return "There was no file name." }
        let to = Self.real(full(path)), root = Self.real(folder)
        guard to.hasPrefix(root + "/") else { return "You can only change files inside the project folder." }
        guard to.range(of: Self.guarded, options: [.regularExpression, .caseInsensitive]) == nil else { return "That file holds settings, so agents can't change it." }
        guard let text = change((try? String(contentsOfFile: to, encoding: .utf8))) else { return "Nothing was changed." }
        do {
            try FileManager.default.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: to, atomically: true, encoding: .utf8)
            return "Saved."
        } catch { return "It couldn't be saved: \(error.localizedDescription)" }
    }

    // MARK: Commands

    /// Nothing is allowed except what's listed: read (not secrets), write in the project, no network, no way to reach other apps.
    private static func profile(_ secrets: [String]) -> String {
        let services = ["com.apple.system.opendirectoryd.libinfo", "com.apple.system.opendirectoryd.membership", "com.apple.system.logger", "com.apple.system.notification_center",
                        "com.apple.logd", "com.apple.cfprefsd.daemon", "com.apple.cfprefsd.agent", "com.apple.FSEvents"].map { "(global-name \"\($0)\")" }.joined()
        return """
        (version 1)(deny default)(allow process-exec process-fork)(allow signal process-info* (target same-sandbox))
        (allow file-read* file-test-existence)(allow sysctl-read)(allow ipc-posix-shm* ipc-posix-sem*)(allow pseudo-tty)(allow file-ioctl (regex #"^/dev/tty"))
        (allow mach-lookup \(services))
        (allow file-write* (literal "/dev/null") (literal "/dev/zero") (regex #"^/dev/tty") (regex #"^/dev/fd/") (subpath (param "ROOT")) (subpath (param "TMP")))
        (deny file-write* (regex #"/\\.([cC][lL][aA][uU][dD][eE]|[cC][oO][dD][eE][xX]|[aA][gG][eE][nN][tT][sS]|[vV][sS][cC][oO][dD][eE])(/|$)") (regex #"/\\.[gG][iI][tT]/([hH][oO][oO][kK][sS]|[cC][oO][nN][fF][iI][gG])(/|$)") (regex #"/\\.[mM][cC][pP]\\.[jJ][sS][oO][nN]$"))
        \(secrets.indices.map { "(deny file-read* (subpath (param \"S\($0)\")))" }.joined())
        """
    }

    static func command(_ command: String, in folder: String, sandboxed: Bool, limit: Double = 120) async -> String {
        let tmp = real(NSTemporaryDirectory()) + "/roundtable-\(UUID().uuidString)", home = NSHomeDirectory()
        let log = tmp + ".log"
        do { try FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) } catch { return "It couldn't start: \(error.localizedDescription)" }
        FileManager.default.createFile(atPath: log, contents: nil, attributes: [.posixPermissions: 0o600])
        defer { try? FileManager.default.removeItem(atPath: tmp); try? FileManager.default.removeItem(atPath: log) }
        guard let out = FileHandle(forWritingAtPath: log) else { return "It couldn't start." }
        defer { try? out.close() }
        var args = ["/bin/zsh", "-o", "NO_BG_NICE", "-c", command]
        if sandboxed {
            let secrets = (ToolPolicy.secrets + ["~/.codex/auth.json"]).map { real(($0 as NSString).expandingTildeInPath) }
            args = ["/usr/bin/sandbox-exec", "-D", "ROOT=" + real(folder), "-D", "TMP=" + tmp] + secrets.enumerated().flatMap { ["-D", "S\($0)=\($1)"] } + ["-p", profile(secrets)] + args
        }
        let p = Process()
        // Its own process group, so everything it started can be stopped with it.
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = ["-e", "setpgrp(0,0); exec @ARGV or exit 127"] + args
        p.currentDirectoryURL = URL(fileURLWithPath: folder)
        // Only what commands need. Nothing that might hold a key.
        let user = NSUserName()
        p.environment = ["PATH": ClaudeCLI.shellPath, "HOME": home, "USER": user, "LOGNAME": user, "SHELL": "/bin/zsh", "LANG": "en_US.UTF-8", "TMPDIR": tmp + "/", "TERM": "dumb"]
        p.standardInput = FileHandle.nullDevice; p.standardOutput = out; p.standardError = out
        do { try p.run() } catch { return "It couldn't start: \(error.localizedDescription)" }
        let end = Date().addingTimeInterval(limit)
        while p.isRunning, Date() < end, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(40)) }
        let late = p.isRunning
        kill(-p.processIdentifier, SIGKILL)
        if late { p.terminate() }
        let text = String(decoding: FileManager.default.contents(atPath: log) ?? Data(), as: UTF8.self)
        let short = text.count > 12_000 ? text.prefix(4_000) + "\n… \(text.count - 12_000) characters left out …\n" + text.suffix(8_000) : text[...]
        return (late ? "Stopped after \(Int(limit)) seconds.\n" : "Exit code \(p.terminationStatus).\n") + short
    }
}
