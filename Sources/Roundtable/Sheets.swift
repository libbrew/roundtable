import SwiftUI
import RoundtableCore

struct NewRoomView: View {
    let create: (Room) -> Void
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var folder = ""
    @AppStorage("lastMode") private var mode: Mode = .vibe
    @State private var agents: [Agent] = []
    @State private var off: Set<UUID> = []
    @State private var editing: UUID?

    private var chosen: [Agent] { agents.filter { !off.contains($0.id) } }
    private var cleanTitle: String { title.trimmingCharacters(in: .whitespaces) }
    private var finalFolder: String {
        if !folder.isEmpty { return folder }
        let name = cleanTitle.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return NSHomeDirectory() + "/Roundtable/" + (name.hasPrefix(".") || name.isEmpty ? "Untitled" : name)
    }
    private var problem: String? {
        if chosen.count < 2 { return "Pick at least two agents so there's someone to debate." }
        let names = chosen.map { $0.name.trimmingCharacters(in: .whitespaces).lowercased() }
        if names.contains("") { return "Every agent needs a name." }
        if Set(names).count < names.count { return "Give each agent a different name." }
        if let p = chosen.lazy.compactMap(store.problem).first { return p }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section("What kind of chat?") {
                    Picker("Mode", selection: $mode) {
                        ForEach(Mode.allCases) { m in
                            VStack(alignment: .leading, spacing: 1) { Text(m.name); Text(m.about).font(.callout).foregroundStyle(.secondary) }.tag(m)
                        }
                    }
                    .pickerStyle(.radioGroup).labelsHidden()
                }
                Section {
                    TextField("Name", text: $title, prompt: Text(mode == .work ? "Product launch" : "Recipe app"))
                    LabeledContent(mode == .work ? "Folder" : "Project folder") {
                        HStack {
                            Text((finalFolder as NSString).abbreviatingWithTildeInPath).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            Button("Choose…", action: choose)
                        }
                    }
                } footer: {
                    Text("\(mode == .work ? "Documents are saved" : "The agents build") here. Only choose an existing folder if you trust what's in it.").font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    ForEach($agents) { $a in
                        HStack {
                            Toggle(isOn: Binding(get: { !off.contains(a.id) }, set: { if $0 { off.remove(a.id) } else { off.insert(a.id) } })) {
                                HStack(spacing: 7) { AILogo(ai: a.runsOn, size: 18); Text(a.name) + Text("  \(a.role)" + (a.ai.map { ", \($0.name)" } ?? "")).foregroundStyle(.secondary) }
                            }
                            .toggleStyle(.checkbox)
                            Spacer()
                            Button(editing == a.id ? "Done" : "Edit") { editing = editing == a.id ? nil : a.id }
                        }
                        if editing == a.id {
                            TextField("Name", text: $a.name)
                            TextField("Role", text: $a.role)
                            TextField("Personality", text: $a.persona, axis: .vertical).lineLimit(2...6)
                            AIPicker(ai: $a.ai, model: $a.model)
                        }
                    }
                    if agents.count < 6 {
                        Button("Add Agent", systemImage: "plus") {
                            let a = Agent(name: "Agent \(agents.count + 1)", role: "Specialist", persona: "", emoji: "", colorIndex: agents.count)
                            agents.append(a); editing = a.id
                        }
                    }
                } header: { Text("Who's in the chat") } footer: {
                    Text("Choose Edit to change someone, or to have them run on Codex, Ollama or another AI.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                Text(problem ?? "").font(.callout).foregroundStyle(Color.attention)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start Chat") {
                    create(Room(title: cleanTitle, folder: finalFolder, agents: chosen.map { var a = $0; a.name = a.name.trimmingCharacters(in: .whitespaces); return a }, mode: mode))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).disabled(problem != nil || cleanTitle.isEmpty)
            }
            .padding(16)
        }
        .frame(width: 520, height: 640)
        .onAppear {
            guard agents.isEmpty else { return }
            agents = mode.team
            // Someone without Claude Code starts with what they do have.
            if store.cli() == nil, CodexCLI() != nil { for i in agents.indices { agents[i].ai = .codex } }
        }
        .onChange(of: mode) { old, new in
            // Swap in the new mode's roles, but keep anyone the user has changed.
            for (was, now) in zip(old.team, new.team) {
                if let i = agents.firstIndex(where: { $0.name == was.name && $0.role == was.role && $0.persona == was.persona }) { agents[i].role = now.role; agents[i].persona = now.persona }
            }
        }
    }

    private func choose() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.prompt = "Use Folder"
        if p.runModal() == .OK, let u = p.url { folder = u.path }
    }
}

struct ConnectionView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var testing = false
    @State private var result: (ok: Bool, text: String)?
    private let gateway = ClaudeCLI.gateway()

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if let c = store.cli() {
                        LabeledContent("Claude Code", value: (c.path as NSString).abbreviatingWithTildeInPath)
                    } else {
                        Label("Claude Code wasn't found on this Mac.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.attention)
                        Link("Get Claude Code", destination: URL(string: "https://claude.com/claude-code")!)
                    }
                    TextField("Custom location", text: $store.customPath, prompt: Text("Found automatically"))
                } header: { AIHeading(ai: .claude) }
                Section {
                    Picker("Connect with", selection: $store.mode) {
                        Text(gateway.map { "My Claude settings (\($0))" } ?? "My Claude settings").tag(ConnectionMode.claudeSettings)
                        Text("My Claude account").tag(ConnectionMode.account)
                    }
                    .pickerStyle(.radioGroup)
                    HStack {
                        Button("Test Connection", action: test).disabled(testing || store.cli() == nil)
                        if store.mode == .account { Button("Sign In…", action: signIn).disabled(store.cli() == nil) }
                        if testing { ProgressView().controlSize(.small) }
                    }
                    if let result {
                        Label(result.text, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(result.ok ? Color.green : Color.attention).textSelection(.enabled)
                    }
                } footer: {
                    Text(gateway == nil
                         ? "Both options use Claude Code on this Mac, so usage counts toward the same plan as the terminal."
                         : "Your Claude settings send requests to a gateway at \(gateway!), which has to be running. Your Claude account skips it. This choice only affects Roundtable.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                OtherAISections()
                Section {} footer: { Text(independent).font(.caption).foregroundStyle(.secondary) }
            }
            .formStyle(.grouped)
            .onChange(of: store.mode) { result = nil }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }.padding(16)
        }
        .frame(width: 520, height: 640)
    }

    private func test() {
        guard let cli = store.cli() else { return }
        testing = true; result = nil
        Task {
            let turn = AgentTurn(cli: cli, folder: NSTemporaryDirectory(), agent: Agent(name: "Test", role: "", persona: "", emoji: "", colorIndex: 0),
                                 systemPrompt: "Reply with one word.", sessionID: nil, access: .discuss)
            do {
                _ = try await turn.run(prompt: "Say ready.", onEvent: { _ in }, approve: { _ in false })
                result = (true, "Connected and ready")
            } catch { result = (false, error.localizedDescription) }
            testing = false
        }
    }

    private func signIn() {
        guard let cli = store.cli() else { return }
        openInTerminal("\(quoted(cli.path)) auth login", name: "Sign in to Claude")
        result = (true, "Finish signing in, then come back and test the connection.")
    }
}

func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// Sign-in steps can ask questions, so they run where the user can see and answer them.
@MainActor func openInTerminal(_ command: String, name: String) {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".command")
    try? "#!/bin/zsh -l\ncd ~\n\(command)\n".write(to: url, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    NSWorkspace.shared.open(url)
}

struct MemoryView: View {
    @ObservedObject var memory: TeamMemory
    @Environment(\.dismiss) private var dismiss
    @State private var new = ""
    @State private var confirming = false

    private var full: Bool { memory.entries.count >= TeamMemory.limit }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle("Remember things between chats", isOn: $memory.enabled)
                } footer: {
                    Text(memory.enabled ? "Agents note lasting things you tell them, and see these notes in every chat. Each new note shows up in the chat, where you can undo it."
                                        : "Agents can't see or change these notes while this is off.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let p = memory.problem { Label(p, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.attention).textSelection(.enabled) }
                Section("What the team knows") {
                    if memory.entries.isEmpty { Text("Nothing yet").foregroundStyle(.secondary) }
                    ForEach(memory.entries) { e in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                TextField("Note", text: Binding(get: { e.text }, set: { memory.edit(e.id, $0) }), axis: .vertical)
                                    .labelsHidden().textFieldStyle(.plain).multilineTextAlignment(.leading)
                                Text("\(e.by.map { "Noted by \($0)" } ?? "Added by you"), \(e.date.formatted(date: .abbreviated, time: .omitted))").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Forget") { memory.remove(e.id) }
                        }
                    }
                    HStack {
                        TextField("New note", text: $new, prompt: Text(full ? "Memory is full. Forget something first." : "Add something they should know")).labelsHidden()
                            .textFieldStyle(.plain).onSubmit(add).disabled(full)
                        Button("Add", action: add).disabled(full || new.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("Forget Everything…") { confirming = true }.disabled(memory.entries.isEmpty)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 520, height: 520)
        .onDisappear { for e in memory.entries where e.text.trimmingCharacters(in: .whitespaces).isEmpty { memory.remove(e.id) } }
        .alert("Forget everything?", isPresented: $confirming) {
            Button("Forget Everything", role: .destructive) { memory.removeAll() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("All \(memory.entries.count) notes will be deleted. Your chats stay, and agents still know what was said in each one.") }
    }

    private func add() { if memory.add(new, by: nil) != nil { new = "" } }
}
