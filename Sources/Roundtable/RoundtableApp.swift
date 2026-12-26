import SwiftUI
import RoundtableCore

@main
struct RoundtableApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) private var delegate
    @StateObject private var store = Store()

    var body: some Scene {
        Window("Roundtable", id: "main") {
            RootView()
                .environmentObject(store)
                .frame(minWidth: 900, minHeight: 600)
                .onAppear { delegate.store = store; store.onEvent = Alerts.shared.handle }
        }
        .defaultSize(width: 1240, height: 800)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Roundtable") {
                    let style = NSMutableParagraphStyle(); style.alignment = .center
                    NSApp.orderFrontStandardAboutPanel(options: [.credits: NSAttributedString(string: independent, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style])])
                    NSApp.activate()
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Group Chat") { NotificationCenter.default.post(name: .newRoom, object: nil) }
                    .keyboardShortcut("n")
            }
        }
    }
}

/// Shown in About and in Connection.
let independent = "Roundtable is an independent app. It isn't made by, endorsed by or affiliated with Claude or Anthropic, Codex or OpenAI, Ollama, or any other AI or service it works with. Their names and logos belong to them, and only show which AI an agent runs on."

extension Notification.Name { static let newRoom = Notification.Name("newRoom") }

final class Delegate: NSObject, NSApplicationDelegate {
    var store: Store?
    func applicationDidFinishLaunching(_ n: Notification) {
        signal(SIGPIPE, SIG_IGN)
        NSApp.setActivationPolicy(.regular)
        Alerts.shared.begin()
    }
    /// Closing the window mid-build doesn't stop the team; the Dock icon brings it back.
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { MainActor.assumeIsolated { store?.isWorking != true } }
    func applicationWillTerminate(_ n: Notification) { MainActor.assumeIsolated { store?.stopAll() } }
}

struct RootView: View {
    enum Sheet: String, Identifiable { case newRoom, connection, tools, memory; var id: String { rawValue } }

    @EnvironmentObject var store: Store
    @State private var selection: UUID?
    @State private var sheet: Sheet?
    @State private var toDelete: RoomEngine?
    @State private var columns: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(selection: $selection) {
                ForEach(store.rooms) { e in
                    RoomRow(engine: e).tag(e.id)
                        .contextMenu { Button("Delete Chat…", role: .destructive) { toDelete = e } }
                }
            }
            .navigationSplitViewColumnWidth(min: 230, ideal: 270)
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 14) {
                    Button("Connectors") { sheet = .tools }
                    Button("Memory") { sheet = .memory }
                    Button("Connection") { sheet = .connection }
                    Spacer()
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).padding(14)
            }
            .toolbar {
                Button { sheet = .newRoom } label: { Label("New Group Chat", systemImage: "square.and.pencil") }
                    .help("New group chat")
            }
        } detail: {
            if let e = store.rooms.first(where: { $0.id == selection }) {
                RoomView(engine: e, memory: store.memory, openConnection: { sheet = .connection }) { working in
                    withAnimation { columns = working ? .detailOnly : .all }
                }
                .id(e.id)
            } else {
                VStack(spacing: 14) {
                    Text(store.rooms.isEmpty ? "No chats yet" : "No chat selected").font(.title3).foregroundStyle(.secondary)
                    Button("New Group Chat…") { sheet = .newRoom }
                }
            }
        }
        .sheet(item: $sheet) { s in
            switch s {
            case .newRoom: NewRoomView { selection = store.add($0).id }
            case .connection: ConnectionView()
            case .tools: ToolsView(hub: store.hub)
            case .memory: MemoryView(memory: store.memory)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .newRoom)) { _ in sheet = .newRoom }
        .task { await store.refreshConnectors() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await store.refreshConnectorsIfStale() } }
        .onAppear { if selection == nil { selection = store.rooms.first?.id } }
        .onReceive(Alerts.shared.$open) { id in if let id, store.rooms.contains(where: { $0.id == id }) { sheet = nil; selection = id } }
        .alert("Delete this chat?", isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }), presenting: toDelete) { e in
            Button("Delete Chat", role: .destructive) { store.remove(e); if selection == e.id { selection = store.rooms.first?.id } }
            Button("Cancel", role: .cancel) {}
        } message: { e in
            Text("\u{201C}\(e.room.title)\u{201D} moves to the Trash. The project folder and everything built in it stay where they are.")
        }
        .alert("Some chats didn't open", isPresented: Binding(get: { store.loadProblem != nil }, set: { if !$0 { store.loadProblem = nil } })) {
            Button("OK") {}
        } message: { Text(store.loadProblem ?? "") }
    }
}

struct RoomRow: View {
    @ObservedObject var engine: RoomEngine
    var body: some View {
        let last = engine.room.messages.last { $0.kind != .notice && !$0.text.isEmpty }
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(engine.room.title).fontWeight(.semibold).lineLimit(1)
                Spacer(minLength: 6)
                if let last { Text(when(last.date)).font(.caption).foregroundStyle(.secondary) }
            }
            Text(engine.status ?? last.map(preview) ?? engine.room.agents.map(\.name).formatted(.list(type: .and)))
                .font(.callout).foregroundStyle(engine.approvals.isEmpty ? Color.secondary : .attention).lineLimit(2)
        }
        .padding(.vertical, 5)
    }

    private func preview(_ m: ChatMessage) -> String {
        let who = m.kind == .user ? m.guest ?? "You" : engine.room.agent(m.agentID)?.name ?? "Stopped"
        return m.only != nil ? "Private message" : "\(who): \(plain(m.text))"
    }
    private func when(_ d: Date) -> String {
        let c = Calendar.current
        if c.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        return c.isDateInYesterday(d) ? "Yesterday" : d.formatted(.dateTime.day().month(.abbreviated))
    }
}

/// The first line of a message without its Markdown marks.
func plain(_ text: String) -> String {
    let line = text.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix("```") } ?? ""
    let bare = line.drop { "#*- ".contains($0) }
    return (try? AttributedString(markdown: String(bare))).map { String($0.characters) } ?? String(bare)
}

extension RoomEngine {
    /// What's happening right now, in a few words. Nil when nothing is.
    private var doing: String { room.way == .work ? "Working" : "Building" }
    var status: String? {
        if !approvals.isEmpty { return "Needs your OK" }
        switch room.phase {
        case .idle: return nil
        case .debating: return round.map { "Debating, round \($0.now) of up to \($0.of)" } ?? "Talking"
        case .planning: return "Writing the plan"
        case .awaitingApproval: return "Plan ready"
        case .building: return room.tasks.isEmpty ? "\(doing)" : "\(doing), \(room.built ?? 0) of \(room.tasks.count) steps done"
        case .reviewing: return room.way == .coder ? "Reviewing the work" : "Checking the work"
        }
    }
}
