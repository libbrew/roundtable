import SwiftUI
import RoundtableCore

/// Everything the agents can connect to: what's connected, what other apps on this Mac have, and more to pick from.
struct ToolsView: View {
    /// A connector on the user's Claude account.
    struct Server: Identifiable {
        let name, status: String
        var id: String { name }
        var needsSignIn: Bool { status.localizedCaseInsensitiveContains("auth") }
    }

    @EnvironmentObject var store: Store
    @ObservedObject var hub: ConnectorHub
    @Environment(\.dismiss) private var dismiss
    @State private var servers: [Server] = []
    @State private var found: [FoundTool] = []
    @State private var busy = true
    @State private var problem: String?
    @State private var search = ""
    @State private var name = ""
    @State private var target = ""
    @State private var toRemove: String?
    private var hasClaude: Bool { store.cli() != nil }

    static func title(_ name: String) -> String {
        Known.all.first { $0.id == name }?.title ?? name.replacingOccurrences(of: "claude.ai ", with: "").split { "-_ ".contains($0) }.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    private var shelf: [Known] {
        let words = search.lowercased().split(separator: " ")
        let have = Set((servers.map(\.name) + hub.names).map { $0.replacingOccurrences(of: "claude.ai ", with: "").lowercased() })
        return Known.all.filter { k in
            !have.contains(k.id) && !have.contains(k.title.lowercased()) && !(k.id == "heygen" && have.contains { $0.contains("heygen") })
                && words.allSatisfy { "\(k.title) \(k.about) \(k.kind)".lowercased().contains($0) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.attention).textSelection(.enabled) }
                Section {
                    if hub.names.isEmpty, servers.isEmpty { Text(busy ? "Checking…" : "Nothing connected yet").foregroundStyle(.secondary) }
                    ForEach(hub.names, id: \.self) { n in row(n) }
                } header: {
                    HStack { Text("Connected"); Spacer(); if busy { ProgressView().controlSize(.mini) } else { Button("Refresh") { Task { await refresh() } }.buttonStyle(.link) } }
                } footer: {
                    note("Every agent can use these, whichever AI they run on. They ask you first. Switch them off for a chat in Details.")
                }
                if !servers.isEmpty {
                    Section {
                        ForEach(servers) { s in
                            HStack {
                                Text(Self.title(s.name))
                                Spacer()
                                if s.needsSignIn { Button("Sign In…") { claudeSignIn(s.name) } }
                                else { Text(s.status.contains("Connected") ? "Connected" : "Not working").font(.callout).foregroundStyle(s.status.contains("Connected") ? Color.green : .attention) }
                            }
                        }
                    } header: { Text("From your Claude account") } footer: { note("Only agents running on Claude can use these. They start off; turn them on for a chat in Details.") }
                }
                if !found.isEmpty {
                    Section {
                        ForEach(found) { t in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(Self.title(t.name))
                                    Text(t.issue ?? "From \(t.sources.formatted(.list(type: .and))). \(t.about).").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer()
                                if t.issue == nil { Button("Add") { add([t]) }.disabled(busy) }
                            }
                        }
                    } header: {
                        let ready = found.filter { $0.issue == nil }
                        HStack { Text("Found in your other apps"); Spacer(); if ready.count > 1 { Button("Add All") { add(ready) }.buttonStyle(.link).disabled(busy) } }
                    } footer: {
                        note("Adding one copies its settings, keys included, into \(hasClaude ? "Claude Code on this Mac" : "Roundtable"). The other app isn't changed. You may need to sign in again.")
                    }
                }
                Section {
                    if hasClaude { HStack {
                        VStack(alignment: .leading) {
                            Text("Your Claude account")
                            Text("Slack, Figma, Asana, HubSpot, Box and many more. What you connect there shows up here, for agents on Claude.").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Link("Open", destination: URL(string: "https://claude.ai/settings/connectors")!)
                    } }
                    TextField("Search", text: $search, prompt: Text("Search \(Known.all.count) connectors")).labelsHidden()
                    if shelf.isEmpty { Text("Nothing here by that name. \(hasClaude ? "Look in your Claude account, or add" : "Add") it below.").foregroundStyle(.secondary) }
                } header: { Text("Add more") }
                ForEach(Known.kinds, id: \.self) { kind in
                    let some = shelf.filter { $0.kind == kind }
                    if !some.isEmpty {
                        Section(kind) {
                            ForEach(some) { k in
                                HStack {
                                    VStack(alignment: .leading) { Text(k.title); Text(k.about + (k.open ? ". No account needed." : "")).font(.caption).foregroundStyle(.secondary) }
                                    Spacer()
                                    Button("Add") { add(k.id, k.json, signIn: !k.open) }.disabled(busy).accessibilityLabel("Add \(k.title)")
                                }
                            }
                            if kind == Known.kinds[0], search.isEmpty, !hub.names.contains("playwright") {
                                HStack {
                                    VStack(alignment: .leading) { Text("Playwright"); Text("Open and test web pages in a real browser. Needs Node.").font(.caption).foregroundStyle(.secondary) }
                                    Spacer()
                                    Button("Add") { add("playwright", #"{"type":"stdio","command":"npx","args":["-y","@playwright/mcp@latest"]}"#, signIn: false) }.disabled(busy)
                                }
                            }
                        }
                    }
                }
                Section {
                    TextField("Name", text: $name, prompt: Text("my-tool"))
                    TextField("Web address or command", text: $target, prompt: Text("https://example.com/mcp"))
                    Button("Add Connector", action: addCustom).disabled(busy || name.isEmpty || target.isEmpty)
                } header: { Text("Add your own") } footer: { note("Any MCP server works. Only add ones you trust: a command runs on your Mac with your access.") }
            }
            .formStyle(.grouped)
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }.padding(16)
        }
        .frame(width: 560, height: 680)
        .task { await refresh() }
        // Back from signing in to a Claude account connector in Terminal.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in if !busy { Task { await refresh() } } }
        .alert("Remove this connector?", isPresented: Binding(get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }), presenting: toRemove) { n in
            Button("Remove", role: .destructive) { work { await hub.remove(n) } }
            Button("Cancel", role: .cancel) {}
        } message: { n in Text("\(Self.title(n)) will be removed\(hasClaude ? " from Claude Code on this Mac, including your terminal" : ""), and you'll be signed out of it.") }
    }

    private func row(_ n: String) -> some View {
        let status = hub.status[n] ?? .checking
        let (text, color): (String, Color) = switch status {
        case .checking: ("Checking…", .secondary)
        case .ready(let k): ("Connected, \(k) tool\(k == 1 ? "" : "s")", .green)
        case .needsSignIn: ("Needs you to sign in", .attention)
        case .signingIn: ("Finish signing in, in your browser", .secondary)
        case .failed(let m): (m, .attention)
        }
        return HStack {
            VStack(alignment: .leading) {
                Text(Self.title(n))
                Text(text).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if status == .needsSignIn { Button("Sign In…") { signIn(n) } }
            if status == .signingIn { ProgressView().controlSize(.small); Button("Cancel") { hub.cancelSignIn() } } else { Button("Remove") { toRemove = n } }
        }
    }

    private func note(_ t: String) -> some View { Text(t).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading) }

    private func refresh() async {
        busy = true
        let cli = store.cli()
        async let others = Task.detached { Importer.find() }.value
        async let checked: Void = hub.check()
        if let cli { servers = Self.parse(await cli.command(["mcp", "list"]).out).filter { $0.name.hasPrefix("claude.ai ") } } else { servers = [] }
        found = await others.filter { !hub.names.contains($0.name) }
        _ = await checked
        busy = false
        await store.refreshConnectors()
    }

    /// Lines look like "name: address - ✔ Connected".
    static func parse(_ out: String) -> [Server] {
        out.split(separator: "\n").compactMap { l in
            guard let a = l.range(of: ": "), let b = l.range(of: " - ", options: .backwards), a.upperBound <= b.lowerBound else { return nil }
            return Server(name: String(l[..<a.lowerBound]), status: String(l[b.upperBound...].drop { !$0.isLetter }))
        }
    }

    /// Does something, says what went wrong if anything did, then looks at everything again.
    private func work(_ job: @escaping () async -> String?) {
        busy = true; problem = nil
        Task { let p = await job(); await refresh(); problem = p }
    }

    private func add(_ n: String, _ json: String, signIn needsSignIn: Bool) {
        busy = true; problem = nil
        Task {
            problem = await hub.add(n, json: json)
            busy = false
            if problem == nil { if needsSignIn { signIn(n) } else { await refresh() } }
        }
    }

    private func add(_ tools: [FoundTool]) {
        work { var wrong: [String] = []; for t in tools { if let p = await hub.add(t.name, json: t.json) { wrong.append("\(Self.title(t.name)): \(p)") } }; return wrong.isEmpty ? nil : wrong.joined(separator: "\n") }
    }

    private func signIn(_ n: String) {
        problem = nil
        Task {
            let p = await hub.signIn(n) { NSWorkspace.shared.open($0) }
            NSApp.activate()
            problem = p.map { "\(Self.title(n)): \($0)" }
        }
    }

    private func addCustom() {
        let n = name.trimmingCharacters(in: .whitespaces), t = target.trimmingCharacters(in: .whitespaces)
        guard n.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else {
            problem = "Use only letters, numbers, dashes and underscores in the name."; return
        }
        let web = t.hasPrefix("http://") || t.hasPrefix("https://")
        // Commands go through the shell so quotes and paths work as they do in Terminal.
        let config: [String: Any] = web ? ["type": "http", "url": t] : ["type": "stdio", "command": "/bin/zsh", "args": ["-c", "exec " + t]]
        guard let d = try? JSONSerialization.data(withJSONObject: config) else { return }
        add(n, String(decoding: d, as: UTF8.self), signIn: false)
        name = ""; target = ""
    }

    private func claudeSignIn(_ n: String) {
        guard let cli = store.cli() else { return }
        openInTerminal("\(quoted(cli.path)) mcp login \(quoted(n))", name: "Sign in to \(n.filter { $0.isLetter || $0.isNumber })")
    }
}
