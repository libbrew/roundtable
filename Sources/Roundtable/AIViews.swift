import SwiftUI
import RoundtableCore

/// An AI's own icon, taken from its app on this Mac. Without the app, its first letter.
struct AILogo: View {
    let ai: AIChoice
    var size: CGFloat = 18

    var body: some View {
        Group {
            if let image = Self.image(ai) { Image(nsImage: image).resizable().interpolation(.high) } else {
                Text(ai.name.prefix(1).uppercased()).font(.system(size: size * 0.62, weight: .bold)).foregroundStyle(Color.primary)
                    .frame(width: size, height: size).background(Color.quote)
            }
        }
        .frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5)).accessibilityHidden(true)
    }

    @MainActor private static var found: [String: NSImage] = [:]
    @MainActor private static func image(_ ai: AIChoice) -> NSImage? {
        let apps = ["claude": "com.anthropic.claudefordesktop", "codex": "com.openai.codex", "OpenAI": "com.openai.codex", "ollama": "com.electron.ollama", "LM Studio": "ai.elementlabs.lmstudio"]
        guard let id = apps[ai.id] ?? apps[ai.name] else { return nil }
        if let i = found[id] { return i }
        // The app's icon file, not the system's version of it: that one is darkened in Dark Mode until Ollama's can't be seen.
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id), let b = Bundle(url: app),
              let name = b.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
              let file = b.url(forResource: (name as NSString).deletingPathExtension, withExtension: "icns"), let whole = NSImage(contentsOf: file) else { return nil }
        // Mac icons have an empty margin of about a tenth on each side.
        let cut = NSImage(size: NSSize(width: 128, height: 128), flipped: false) { r in
            whole.draw(in: r.insetBy(dx: -r.width * 0.123, dy: -r.height * 0.123)); return true
        }
        found[id] = cut
        return cut
    }
}

extension Agent { var runsOn: AIChoice { ai ?? .claude } }

/// Which AI an agent runs on, and which model.
struct AIPicker: View {
    @EnvironmentObject var store: Store
    @Binding var ai: AIChoice?
    @Binding var model: String

    private var choices: [AIChoice] {
        var c = [AIChoice.codex, .ollama] + store.services.map(\.choice)
        if let ai, !c.contains(where: { $0.id == ai.id }) { c.append(ai) }
        return c
    }
    private var found: [AIModel] { if let ai, case .success(let m)? = store.models[ai.id] { return m }; return [] }

    var body: some View {
        Picker("AI", selection: Binding(get: { ai?.id ?? "" }, set: { id in ai = choices.first { $0.id == id }; model = ""; pickFirst() })) {
            Text("Claude").tag("")
            ForEach(choices) { Text($0.name).tag($0.id) }
        }
        Group {
            if let ai {
                switch store.models[ai.id] {
                case .failure(let e)?:
                    HStack(alignment: .firstTextBaseline) {
                        Text(e.localizedDescription).foregroundStyle(Color.attention).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Try Again") { Task { await store.refreshModels(ai) } }
                    }
                case .success(let all)? where all.isEmpty:
                    Text(ai.id == AIChoice.ollama.id ? "Ollama has no models yet. Open Connection to see how to add one." : "\(ai.name) has no models to choose from.").foregroundStyle(Color.attention)
                case .success(let all)?:
                    Picker("Model", selection: $model) {
                        if ai.id == AIChoice.codex.id { Text("Codex default").tag("") } else if model.isEmpty { Text("Choose…").tag("") }
                        ForEach(all) { Text($0.name).tag($0.id) }
                        if !model.isEmpty, !all.contains(where: { $0.id == model }) { Text("\(model) (not available)").tag(model) }
                    }
                case nil:
                    HStack { Text("Looking for models…").foregroundStyle(.secondary); Spacer(); ProgressView().controlSize(.small) }
                }
                Text(store.where(ai, model)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Picker("Model", selection: $model) {
                    Text("Claude Code default").tag("")
                    Text("Opus").tag("opus"); Text("Sonnet").tag("sonnet"); Text("Haiku").tag("haiku"); Text("Fable").tag("fable")
                }
            }
        }
        .task(id: ai?.id) {
            guard let ai else { return }
            if case .success(let m)? = store.models[ai.id], !m.isEmpty {} else { await store.refreshModels(ai) }
            pickFirst()
        }
    }

    /// Ollama and Codex always have a sensible first choice. A service can have hundreds of models at different prices, so the user picks.
    private func pickFirst() {
        if ai?.id == AIChoice.ollama.id, model.isEmpty, let first = found.first { model = first.id }
    }
}

extension Store {
    /// Where the chat goes with this choice, in a sentence.
    func `where`(_ ai: AIChoice, _ model: String) -> String {
        let shared = "the chat, its photos, shared memory and any files this agent opens"
        switch ai.id {
        case AIChoice.codex.id: return "OpenAI receives \(shared). It counts toward your Codex limit."
        case AIChoice.ollama.id:
            if case .success(let m)? = models[ai.id], m.first(where: { $0.id == model })?.remote == true { return "This model runs on Ollama's servers, which receive \(shared)." }
            return "Runs on this Mac, so what it reads isn't sent anywhere. What it says in the chat still reaches the other agents' AIs. Smaller models follow a debate less well and can be slow."
        default:
            if services.first(where: { $0.id == ai.id })?.isLocal == true { return "Runs on this Mac." }
            return "\(ai.name) receives \(shared), and may charge for it."
        }
    }

    /// Nil when this agent is ready to talk.
    func problem(_ a: Agent) -> String? {
        guard let ai = a.ai, ai.id != AIChoice.codex.id, a.model.isEmpty else { return nil }
        return "Choose a model for \(a.name)."
    }
}

/// In Details: one line per person, opening their AI and model.
struct PersonAI: View {
    @ObservedObject var engine: RoomEngine
    let agent: Agent
    @State private var open = false
    @State private var ai: AIChoice?
    @State private var model = ""

    private var label: String {
        guard let ai = agent.ai else { return agent.model.isEmpty ? "Claude" : "Claude \(agent.model.capitalized)" }
        return agent.model.isEmpty ? ai.name : "\(ai.name), \(agent.model.split(separator: "/").last.map(String.init) ?? agent.model)"
    }

    var body: some View {
        HStack {
            Text(agent.name)
            Spacer(minLength: 8)
            Button { ai = agent.ai; model = agent.model; open = true } label: {
                HStack(spacing: 6) { AILogo(ai: agent.runsOn, size: 16); Text(label).lineLimit(1).truncationMode(.middle) }
            }
                .disabled(engine.isWorking).accessibilityLabel("\(agent.name) runs on \(label). Change")
                .popover(isPresented: $open) {
                    Form { AIPicker(ai: $ai, model: $model) }.formStyle(.grouped).frame(width: 380, height: 230)
                }
        }
        // Saved on closing, so an unfinished choice never reaches the chat.
        .onChange(of: open) { if !open, ai == nil || ai?.id == AIChoice.codex.id || !model.isEmpty { engine.setAI(agent.id, ai, model: model) } }
    }
}

struct AIHeading: View {
    let ai: AIChoice
    var body: some View { HStack(spacing: 7) { AILogo(ai: ai, size: 18); Text(ai.name) } }
}

/// The part of Connection for everything that isn't Claude.
struct OtherAISections: View {
    @EnvironmentObject var store: Store
    @State private var codex: Bool?
    @State private var adding = false
    @State private var toRemove: AIService?

    var body: some View {
        Section {
            if let c = CodexCLI() {
                HStack {
                    switch codex {
                    case nil: Text("Checking…").foregroundStyle(.secondary)
                    case true?: Label("Signed in and ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case false?: Label("Not signed in", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.attention)
                    }
                    Spacer()
                    if codex == false { Button("Sign In…") { openInTerminal("\(quoted(c.path)) login", name: "Sign in to Codex") } }
                    Button("Check Again", action: check)
                }
            } else {
                HStack { Text("Not installed").foregroundStyle(.secondary); Spacer(); Link("Get Codex", destination: URL(string: "https://developers.openai.com/codex/cli")!) }
            }
        } header: { AIHeading(ai: .codex) }
        Section {
            HStack {
                switch store.models[AIChoice.ollama.id] {
                case nil: Text("Checking…").foregroundStyle(.secondary)
                case .success(let m)? where m.isEmpty: Text("Running, but it has no models yet")
                case .success(let m)?: Label("Ready with \(m.count) model\(m.count == 1 ? "" : "s")", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .failure(let e)?: Text(app == nil ? "Not installed" : e.localizedDescription).foregroundStyle(.secondary)
                }
                Spacer()
                if let app {
                    if case .failure? = store.models[AIChoice.ollama.id] { Button("Open Ollama") { NSWorkspace.shared.open(app); recheck() } }
                    Button("Check Again", action: check)
                } else { Link("Get Ollama", destination: URL(string: "https://ollama.com/download")!) }
            }
            if case .success(let m)? = store.models[AIChoice.ollama.id], m.isEmpty { Link("Choose a model to download", destination: URL(string: "https://ollama.com/search?c=tools")!) }
        } header: { AIHeading(ai: .ollama) } footer: {
            Text("Free models that run on your Mac. Pick one marked \u{201C}tools\u{201D} if it should build things, not just talk.").font(.caption).foregroundStyle(.secondary)
        }
        Section {
            ForEach(store.services) { s in
                HStack {
                    AILogo(ai: s.choice, size: 24)
                    VStack(alignment: .leading) {
                        Text(s.name)
                        switch store.models[s.id] {
                        case nil: Text(s.url).font(.caption).foregroundStyle(.secondary)
                        case .success(let m)?: Text("Ready with \(m.count) model\(m.count == 1 ? "" : "s")").font(.caption).foregroundStyle(.green)
                        case .failure(let e)?: Text(e.localizedDescription).font(.caption).foregroundStyle(Color.attention).textSelection(.enabled)
                        }
                    }
                    Spacer()
                    Button("Remove") { toRemove = s }
                }
            }
            Button("Add a Service…") { adding = true }
        } header: { Text("Other services") } footer: {
            Text("Gemini, OpenRouter, LM Studio and others, with your own key. Keys are kept in your Mac's keychain.").font(.caption).foregroundStyle(.secondary)
        }
        .task { check() }
        .sheet(isPresented: $adding) { AddServiceView() }
        .alert("Remove this service?", isPresented: Binding(get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }), presenting: toRemove) { s in
            Button("Remove", role: .destructive) { store.removeService(s) }
            Button("Cancel", role: .cancel) {}
        } message: { s in Text("Its key is deleted from your keychain, and agents using \(s.name) will need another AI.") }
    }

    private var app: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.electron.ollama") }

    private func check() {
        Task { codex = await CodexCLI()?.signedIn() ?? false }
        for a in [AIChoice.ollama] + store.services.map(\.choice) { Task { await store.refreshModels(a) } }
    }

    private func recheck() {
        Task {
            for _ in 0..<15 {
                try? await Task.sleep(for: .seconds(1))
                await store.refreshModels(.ollama)
                if case .success? = store.models[AIChoice.ollama.id] { return }
            }
        }
    }
}

struct AddServiceView: View {
    struct Known: Identifiable, Hashable { let name, url, keys: String; var id: String { name } }
    static let known = [
        Known(name: "Gemini", url: "https://generativelanguage.googleapis.com/v1beta/openai", keys: "https://aistudio.google.com/apikey"),
        Known(name: "OpenRouter", url: "https://openrouter.ai/api/v1", keys: "https://openrouter.ai/keys"),
        Known(name: "OpenAI", url: "https://api.openai.com/v1", keys: "https://platform.openai.com/api-keys"),
        Known(name: "Mistral", url: "https://api.mistral.ai/v1", keys: "https://console.mistral.ai/api-keys"),
        Known(name: "Groq", url: "https://api.groq.com/openai/v1", keys: "https://console.groq.com/keys"),
        Known(name: "DeepSeek", url: "https://api.deepseek.com/v1", keys: "https://platform.deepseek.com/api_keys"),
        Known(name: "Grok", url: "https://api.x.ai/v1", keys: "https://console.x.ai"),
        Known(name: "LM Studio", url: "http://127.0.0.1:1234/v1", keys: ""),
    ]
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var pick = "Gemini"
    @State private var name = ""
    @State private var url = ""
    @State private var key = ""
    @State private var problem: String?

    private var preset: Known? { Self.known.first { $0.name == pick } }
    private var needsKey: Bool { preset.map { !$0.keys.isEmpty } ?? false }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Service", selection: $pick) {
                        ForEach(Self.known) { Text($0.name).tag($0.name) }
                        Divider()
                        Text("Another one").tag("")
                    }
                    if preset == nil {
                        TextField("Name", text: $name, prompt: Text("My service"))
                        TextField("Web address", text: $url, prompt: Text("https://example.com/v1"))
                    }
                    if needsKey || preset == nil { SecureField(needsKey ? "API key" : "API key, if it needs one", text: $key, prompt: Text("Paste it here")) }
                    if let k = preset?.keys, let u = URL(string: k) { Link("Get a key from \(pick)", destination: u) }
                } footer: {
                    Text(pick == "LM Studio" ? "Turn on the server in LM Studio's Developer tab first."
                         : preset == nil ? "It has to offer an OpenAI-compatible address, which usually ends in /v1."
                         : "\(pick) receives whatever its agent reads: the chat, photos, shared memory and files it opens. It may charge for use.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.attention) }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add", action: add).keyboardShortcut(.defaultAction).disabled(preset == nil ? name.isEmpty || url.isEmpty : needsKey && key.isEmpty)
            }
            .padding(16)
        }
        .frame(width: 460, height: 320)
        .onChange(of: pick) { problem = nil }
    }

    private func add() {
        let clean = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
        let s = AIService(name: preset?.name ?? clean(name), url: preset?.url ?? clean(url))
        if let p = store.addService(s, key: clean(key)) { problem = p; return }
        Task { await store.refreshModels(s.choice) }
        dismiss()
    }
}
