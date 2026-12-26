import SwiftUI
import RoundtableCore

struct RoomView: View {
    @ObservedObject var engine: RoomEngine
    let memory: TeamMemory
    let openConnection: () -> Void
    /// Called when the work pane opens or closes, so the window can make room.
    var onWork: (Bool) -> Void = { _ in }
    @State private var working = false
    @State private var draft = ""
    @State private var mode: SendMode = .debate
    @State private var files: [Attachment] = []
    @State private var adding = 0
    @State private var fileProblem: String?
    @State private var dropping = false
    @State private var pasteWatcher: Any?
    @State private var showDetails = false
    @State private var showTalk = false
    @State private var talk: Conversation?
    /// Who the next message is for, in private. Empty means everyone.
    @State private var whisper: [UUID] = []
    @Environment(\.accessibilityReduceMotion) private var still
    @FocusState private var focused: Bool

    private var room: Room { engine.room }

    var body: some View {
        HStack(spacing: 0) {
            chat.frame(width: working ? 390 : nil)
            if working {
                Divider()
                WorkPane(engine: engine)
            }
        }
        .navigationTitle(room.title)
        .navigationSubtitle(engine.status ?? room.agents.map(\.name).formatted(.list(type: .and)))
        .toolbar {
            ToolbarItem {
                Button { setWork(!working) } label: { Text(working ? "Hide \(workName)" : "Show \(workName)") }
                    .help(working ? "Go back to just the chat" : "See the project next to the chat")
            }
            ToolbarItem {
                Button("Details") { showDetails.toggle() }
                    .popover(isPresented: $showDetails, arrowEdge: .bottom) { Details(engine: engine, whisper: { a in showDetails = false; goPrivate([a.id]) }) { a in showDetails = false; callOn(a) } }
            }
        }
        .alert("Couldn't add that file", isPresented: Binding(get: { fileProblem != nil }, set: { if !$0 { fileProblem = nil } })) {
            Button("OK") {}
        } message: { Text(fileProblem ?? "") }
        .onAppear { focused = true; watchPaste(); if room.phase == .building || room.phase == .reviewing || room.buildStart != nil { setWork(true) } else { onWork(false) } }
        .onDisappear { talk?.talk.end(); talk = nil; if let w = pasteWatcher { NSEvent.removeMonitor(w) }; pasteWatcher = nil }
        .onChange(of: room.buildStart) { _, start in if start != nil { showTalk = false; setWork(true) } }
    }

    private var workName: String { room.way == .work ? "Documents" : room.way == .vibe ? "App" : "Work" }

    private func setWork(_ on: Bool) { working = on; onWork(on) }

    private var chat: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if room.messages.isEmpty { intro }
                        let hidden = working && !showTalk ? min(room.buildStart ?? 0, room.messages.count) : 0
                        if working, let n = room.buildStart, n > 0 {
                            Button(showTalk ? "Hide the discussion" : "Show the discussion, \(n) messages") { showTalk.toggle() }
                                .buttonStyle(.plain).font(.callout).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 9)
                                .background(Color.bubble, in: RoundedRectangle(cornerRadius: 8))
                        }
                        ForEach(Array(room.messages.enumerated()).dropFirst(hidden), id: \.element.id) { i, m in
                            MessageRow(message: m, index: i, engine: engine, memory: memory, compact: working, openConnection: openConnection) { id in
                                withAnimation { proxy.scrollTo(id, anchor: .center) }
                            }
                            // An agent's message is already on screen when it's finished, so only the rest arrives.
                            .modifier(Arrive(new: m.kind != .agent && m.kind != .plan && m.date.timeIntervalSinceNow > -1.5))
                            .id(m.id)
                        }
                        if let live = engine.live, let a = room.agent(live.agentID) {
                            Bubble(name: a.name, color: a.color, ai: a.runsOn, compact: working) { LiveText(live: live, people: room.agents, next: engine.upNext, mode: room.way, color: a.color) }
                                .modifier(Arrive(new: true)).id("live \(live.agentID)")
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 20).padding(.vertical, 18)
                    .frame(maxWidth: 900).frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: [room.messages.count, engine.approvals.count, engine.live == nil ? 0 : 1, room.phase == .awaitingApproval ? 1 : 0, working ? 1 : 0]) {
                    // Wait for anything new below the chat to take its space first.
                    Task {
                        try? await Task.sleep(for: .milliseconds(80))
                        withAnimation { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
            }
            VStack(spacing: 12) {
                ForEach(engine.approvals) { a in ApprovalCard(engine: engine, approval: a) }
                if let talk {
                    TalkBar(talk: talk.talk, mouth: talk.mouth, meter: talk.meter, engine: engine, compact: working, end: endTalk)
                        .transition(still ? .opacity : .scale(scale: 0.96, anchor: .bottom).combined(with: .opacity))
                } else { composer.transition(.opacity) }
            }
            .padding(.horizontal, working ? 14 : 20).padding(.bottom, 16).padding(.top, 4)
            .frame(maxWidth: 900)
        }
        .frame(maxWidth: .infinity)
        .background(Color.chat)
        .overlay { if dropping { Rectangle().strokeBorder(Color.accentColor, lineWidth: 3).allowsHitTesting(false) } }
        .dropDestination(for: URL.self) { urls, _ in add(urls); return !urls.isEmpty } isTargeted: { dropping = $0 }
    }

    private func callOn(_ a: Agent) {
        if !draft.isEmpty && !draft.hasSuffix(" ") { draft += " " }
        draft += "@\(a.name) "
        focused = true
        // Focusing a field selects its text; keep the cursor after the name instead.
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            if let field = NSApp.keyWindow?.firstResponder as? NSTextView { field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0)) }
        }
    }

    private var intro: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) { ForEach(room.agents) { Avatar(name: $0.name, color: $0.color, size: 44, ai: $0.runsOn) } }
            Text("What should the team work on?").font(.title2.weight(.semibold)).padding(.top, 6)
            Text("Pick Debate to have them argue it out and write a plan, or Quick chat to just talk. Nothing gets \(room.way == .work ? "written" : "built") until you say so.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 400)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 60)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !files.isEmpty || adding > 0 {
                HStack(spacing: 8) {
                    ForEach(files) { f in
                        Thumbnail(file: f, height: 56).overlay(alignment: .topTrailing) {
                            Button { files.removeAll { $0.id == f.id } } label: {
                                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.7))
                            }
                            .buttonStyle(.plain).padding(3).help("Remove").accessibilityLabel("Remove \(f.name)")
                        }
                    }
                    if adding > 0 { ProgressView().controlSize(.small) }
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                Button(action: choose) {
                    Image(systemName: "plus").font(.system(size: 15, weight: .medium)).frame(width: 34, height: 34).background(Color.bubble, in: Circle()).contentShape(Circle())
                }
                .buttonStyle(.plain).accessibilityLabel("Add Photo or Video")
                .help("Add photos or videos. You can also drop them on the chat or paste a screenshot. Agents see still frames from videos and can't hear sound.")
                TextField(!whisper.isEmpty ? "Message \(names(whisper)) in private" : engine.isWorking ? "Jump in" : "Message the group", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain).font(.system(size: 14)).lineLimit(1...8).focused($focused).onSubmit(send)
                    .padding(.horizontal, 14).padding(.vertical, 8).frame(minHeight: 34)
                    .background(whisper.isEmpty ? .clear : Color.bubble, in: RoundedRectangle(cornerRadius: 17))
                    .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(Color.hairline))
                if engine.isWorking { Button("Stop") { engine.stop() }.keyboardShortcut(".").frame(height: 34) }
                if canSend {
                    Button(action: send) {
                        Image(systemName: "arrow.up").font(.system(size: 14, weight: .bold)).foregroundStyle(.white).frame(width: 34, height: 34).background(Color.mine, in: Circle())
                    }
                    .buttonStyle(.plain).help("Send").accessibilityLabel("Send")
                }
                if !canSend {
                    Button(action: startTalk) {
                        Image(systemName: "waveform").font(.system(size: 14, weight: .medium)).frame(width: 34, height: 34).background(Color.bubble, in: Circle()).contentShape(Circle())
                    }
                    .buttonStyle(.plain).help("Talk out loud with the team").accessibilityLabel("Talk Out Loud")
                }
                if !whisper.isEmpty { Button("Back to Everyone") { goPrivate([]) }.frame(height: 34) }
                else if !engine.isWorking {
                    Picker("Mode", selection: $mode) { ForEach(SendMode.allCases) { Text($0.rawValue).tag($0) } }
                        .labelsHidden().fixedSize().frame(height: 34)
                        .help("Debate: they argue it out and write a plan. Quick chat: one reply each, or only from the people you @mention.")
                }
            }
            if let p = privacy {
                (Text(Image(systemName: "lock.fill")) + Text("  " + p.text)).font(.callout).foregroundStyle(p.urgent ? Color.attention : .secondary).padding(.leading, 56)
            } else if let who = answering { Text(who).font(.callout).foregroundStyle(.secondary).padding(.leading, 56) }
        }
    }

    private func startTalk() {
        let t = Conversation(engine: engine, mode: mode, whisper: whisper)
        withAnimation(.spring(duration: 0.35, bounce: 0.2)) { talk = t }
        t.talk.start()
    }
    private func endTalk() {
        if let t = talk?.talk { mode = t.mode; whisper = t.whisper; t.end() }
        withAnimation(.easeOut(duration: 0.2)) { talk = nil }
        focused = true
    }

    private func goPrivate(_ who: [UUID]) {
        if let t = talk { t.talk.whisper = who } else { withAnimation(.easeOut(duration: 0.2)) { whisper = who }; focused = true }
    }

    private func send() {
        guard canSend else { return }
        var text = draft
        switch Whisper.read(draft, room.agents) {
        case .none: break
        case .to(let ids, let rest): goPrivate(ids); whisper = ids; text = rest
        case .leave(let rest): goPrivate([]); whisper = []; text = rest
        // The hint under the box says what's missing.
        case .unclear: return
        }
        // Naming someone without a message just opens the private chat.
        guard !text.isEmpty || !files.isEmpty else { draft = ""; return }
        if whisper.isEmpty { engine.send(text, attachments: files, mode: mode) } else {
            guard files.isEmpty else { return }
            engine.send(text, only: whisper, mode: .chat)
        }
        draft = ""; files = []
    }

    private func names(_ ids: [UUID]) -> String { ids.compactMap { room.agent($0)?.name }.formatted(.list(type: .and)) }

    /// Who a message would go to, or why it can't go yet.
    private var privacy: (text: String, urgent: Bool)? {
        let to: [UUID]
        switch Whisper.read(draft, room.agents) {
        case .unclear: return ("Add a name, like @PrivateChat \(room.agents[0].name). It won't be sent until you do.", true)
        case .to(let ids, _): to = ids
        case .leave: return ("Everyone will see this", false)
        case .none: to = whisper
        }
        guard !to.isEmpty else { return nil }
        if !files.isEmpty { return ("Photos and videos can't be sent in private. Remove them, or go back to everyone.", true) }
        return ("Only \(names(to)) will see this" + (engine.isWorking ? ", when the team is done" : ""), false)
    }

    /// An @ in a quick chat changes who replies, so say so before it's sent.
    private var answering: String? {
        let named = engine.named(in: draft)
        guard mode == .chat, !engine.isWorking, !named.isEmpty, named.count < room.agents.count else { return nil }
        return "Only \(named.map(\.name).formatted(.list(type: .and))) will answer"
    }

    private var canSend: Bool { adding == 0 && privacy?.urgent != true && !(files.isEmpty && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }

    private func choose() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.image, .movie]; p.allowsMultipleSelection = true; p.prompt = "Add"
        if p.runModal() == .OK { add(p.urls) }
    }

    private func add(_ urls: [URL]) {
        for u in urls {
            guard Attachment.canRead(u) else { fileProblem = "\(u.lastPathComponent) isn't a photo or video."; continue }
            guard files.count + adding < 8 else { fileProblem = "You can add up to 8 files to one message."; return }
            adding += 1
            Task {
                do { files.append(try await Attachment.make(from: u, in: engine.filesFolder)) } catch { fileProblem = error.localizedDescription }
                adding -= 1
            }
        }
    }

    /// ⌘V with an image or media file on the clipboard adds it; pasting text works as usual.
    private func watchPaste() {
        guard pasteWatcher == nil else { return }
        pasteWatcher = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard e.modifierFlags.intersection([.command, .shift, .option, .control]) == .command, e.charactersIgnoringModifiers == "v",
                  e.window?.attachedSheet == nil, e.window?.sheetParent == nil else { return e }
            let b = NSPasteboard.general
            let urls = (b.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).filter(Attachment.canRead)
            if !urls.isEmpty { add(urls); return nil }
            guard b.string(forType: .string) == nil, let image = NSImage(pasteboard: b), let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return e }
            let u = FileManager.default.temporaryDirectory.appendingPathComponent("Pasted \(UUID().uuidString.prefix(6)).png")
            do { try png.write(to: u); add([u]) } catch { fileProblem = error.localizedDescription }
            return nil
        }
    }
}

// MARK: Messages

struct Avatar: View {
    let name: String, color: Color
    var size: CGFloat = 34
    var ai: AIChoice?
    var body: some View {
        Text(name.prefix(1).uppercased()).font(.system(size: size * 0.44, weight: .semibold)).foregroundStyle(Color.initial)
            .frame(width: size, height: size).background(color, in: Circle())
            .overlay(alignment: .bottomTrailing) {
                if let ai {
                    let s = (size * 0.44).rounded()
                    AILogo(ai: ai, size: s).padding(1.5).background(Color.chat, in: RoundedRectangle(cornerRadius: s * 0.24 + 1.5)).offset(x: 6, y: 5)
                }
            }
            .accessibilityHidden(true)
    }
}

/// Someone else's message. In the narrow chat beside the work, it drops the bubble to save room.
struct Bubble<Content: View>: View {
    let name: String, color: Color
    var ai: AIChoice?
    var compact = false
    var under: String?
    var urgent = false
    var locked = false
    var copy: String?
    /// Outlined and full width, for the plan.
    var outlined = false
    @ViewBuilder let content: Content
    @State private var hover = false

    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            if !compact { Avatar(name: name, color: color, ai: ai).help(ai.map { "\(name) on \($0.name)" } ?? name).padding(.bottom, under == nil ? 0 : 21) }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    if compact, let ai { AILogo(ai: ai, size: 14).help(ai.name) }
                    Text(name).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(color)
                }
                .padding(.leading, compact ? 0 : 13)
                if compact { content } else if outlined {
                    content.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.hairline))
                } else {
                    content.padding(.horizontal, 13).padding(.vertical, 9).background(Color.bubble, in: shape)
                }
                if let under { (locked ? Text(Image(systemName: "lock.fill")).font(.system(size: 9)) + Text("  " + under) : Text(under)).font(.callout).foregroundStyle(urgent ? Color.attention : .secondary).padding(.leading, compact ? 0 : 13) }
            }
            .frame(maxWidth: compact ? .infinity : 600, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            if let copy { CopyButton(title: "Copy Message", icon: true) { copy }.opacity(hover ? 1 : 0).frame(width: 18).padding(.bottom, 10) }
            if !compact { Spacer(minLength: 0) }
        }
        .contentShape(Rectangle()).onHover { hover = $0 }
        .accessibilityElement(children: .contain).accessibilityLabel(ai.map { "\(name), on \($0.name)" } ?? name)
    }

    private var shape: UnevenRoundedRectangle { UnevenRoundedRectangle(topLeadingRadius: 17, bottomLeadingRadius: 5, bottomTrailingRadius: 17, topTrailingRadius: 17) }
}

struct MessageRow: View {
    let message: ChatMessage
    let index: Int
    @ObservedObject var engine: RoomEngine
    let memory: TeamMemory
    let compact: Bool
    let openConnection: () -> Void
    let jump: (UUID) -> Void
    @State private var hover = false

    private var room: Room { engine.room }

    var body: some View {
        switch message.kind {
        case .user:
            if let g = message.guest {
                Bubble(name: g, color: .secondary, compact: compact, copy: message.text) { Markdown(text: message.text, people: room.agents) }
            } else if compact {
                Bubble(name: "You", color: .primary, compact: true, copy: message.text) { mine(.labelColor); if let o = message.only { lock(o) } }
            } else {
                HStack(alignment: .bottom, spacing: 8) {
                    Spacer(minLength: 60)
                    if !message.text.isEmpty { CopyButton(title: "Copy Message", icon: true) { message.text }.opacity(hover ? 1 : 0).padding(.bottom, 10) }
                    VStack(alignment: .trailing, spacing: 6) {
                        mine(message.only == nil ? .white : .labelColor)
                        if let o = message.only { lock(o) } else if message.waiting == true { Text(engine.willAnswer(message) ? "The team will answer after the private chat" : "Stopped before it was read. Send it again if you still want to.").font(.callout).foregroundStyle(.secondary) }
                    }.frame(maxWidth: 520, alignment: .trailing)
                }
                .contentShape(Rectangle()).onHover { hover = $0 }
                .accessibilityElement(children: .contain).accessibilityLabel("You")
            }
        case .notice where message.memory != nil:
            MemoryNote(change: message.memory!, who: room.agent(message.agentID)?.name ?? "The team", memory: memory)
        case .notice where message.needs != nil:
            let on = room.connectors?.contains(message.needs!) == true
            note(message.text) {
                if on { Text("Now on") } else { Button("Turn On for This Chat") { engine.setConnector(message.needs!, on: true) }.controlSize(.small) }
            }
        case .notice:
            note(message.text == RoomEngine.finished ? (room.way == .coder ? message.text : "All done") : message.text) { if message.text == RoomEngine.finished {
                Button("Open Folder") { openFolder(room) }.controlSize(.small)
                if !compact, room.messages.last(where: { $0.text == RoomEngine.finished })?.id == message.id { UndoButton(engine: engine).controlSize(.small) }
            } }
        case .error:
            VStack(alignment: .leading, spacing: 10) {
                Text("The chat stopped").fontWeight(.semibold).foregroundStyle(Color.attention)
                Text(message.text).textSelection(.enabled)
                Button("Open Connection", action: openConnection)
            }
            .padding(14).frame(maxWidth: 600, alignment: .leading).overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.attention))
        case .agent:
            if let a = room.agent(message.agentID) {
                Bubble(name: a.name, color: a.color, ai: message.ai ?? a.runsOn, compact: compact, under: message.only.map(audience) ?? stand, urgent: message.only == nil && message.stance == .disagree, locked: message.only != nil, copy: message.text) {
                    VStack(alignment: .leading, spacing: 7) {
                        if !compact, let q = quoted, let who = room.agent(q.agentID) {
                            Button { jump(q.id) } label: {
                                (Text(who.name).fontWeight(.semibold).foregroundStyle(who.color) + Text("  " + opening(q.text)).foregroundStyle(.secondary))
                                    .font(.callout).lineLimit(1).padding(.horizontal, 10).padding(.vertical, 6)
                                    .background(Color.quote, in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).help("Show the message this answers")
                        }
                        Markdown(text: message.text, people: room.agents)
                        if !message.activity.isEmpty { Steps(activity: message.activity, mode: room.way) }
                    }
                }
            }
        case .plan:
            if let a = room.agent(message.agentID) {
                Bubble(name: a.name, color: a.color, ai: message.ai ?? a.runsOn, compact: compact, copy: message.text, outlined: true) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("The plan").font(.system(size: 16, weight: .semibold))
                        Markdown(text: message.text, people: room.agents)
                        if isLatestPlan, !room.tasks.isEmpty { tasks }
                        if isLatestPlan, room.phase == .awaitingApproval, !engine.isWorking {
                            HStack {
                                Button { engine.buildPlan() } label: { Text(room.way == .work ? "Go Ahead" : "Build It").fontWeight(.semibold).padding(.horizontal, 6) }.buttonStyle(.borderedProminent).tint(.mine)
                                Button("Keep Debating") { engine.debateMore() }
                            }
                            .controlSize(.large)
                        }
                    }
                }
            }
        }
    }

    /// A quote without the @name it was itself aimed at.
    private func opening(_ t: String) -> String {
        let p = plain(t), names = room.agents.map(\.name)
        guard let n = names.first(where: { p.lowercased().hasPrefix("@" + $0.lowercased()) }) else { return p }
        return p.dropFirst(n.count + 1).trimmingCharacters(in: CharacterSet(charactersIn: " ,:"))
    }

    private var isLatestPlan: Bool { room.messages.last { $0.kind == .plan }?.id == message.id }

    private var tasks: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            ForEach(Array(room.tasks.enumerated()), id: \.offset) { i, t in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(i + 1)").monospacedDigit().foregroundStyle(.secondary)
                    Text(plain(t.title)).lineLimit(1).help(t.text)
                    Spacer(minLength: 8)
                    if let a = room.agent(t.agentID) { Text(a.name).fontWeight(.medium).foregroundStyle(a.color) }
                }
            }
        }
        .font(.system(size: 13.5))
    }

    /// The message being answered: the last thing said by the first person named with an @.
    private var quoted: ChatMessage? {
        let named = room.agents.filter { $0.id != message.agentID }.compactMap { a in message.text.range(of: "@" + a.name, options: .caseInsensitive).map { ($0.lowerBound, a.id) } }
        guard let who = named.min(by: { $0.0 < $1.0 })?.1 else { return nil }
        return room.messages.prefix(index).last { $0.agentID == who && $0.kind == .agent }
    }

    private func audience(_ ids: [UUID]) -> String { "Only you\(ids.count > 1 ? ", " : " and ")\(ids.compactMap { room.agent($0)?.name }.formatted(.list(type: .and)))" }

    private var stand: String? {
        switch message.stance {
        case .disagree: return "Disagrees"
        case .agree:
            // Since the user last spoke, had they been against it?
            let before = room.messages.prefix(index)
            let start = before.lastIndex { $0.kind == .user } ?? 0
            return before.suffix(from: min(start, before.endIndex)).last { $0.kind == .agent && $0.agentID == message.agentID }?.stance == .disagree ? "Now agrees" : "Agrees"
        default: return nil
        }
    }

    private func lock(_ ids: [UUID]) -> some View {
        (Text(Image(systemName: "lock.fill")).font(.system(size: 9)) + Text("  " + (message.waiting == true ? !engine.willAnswer(message) ? "Stopped before it was read. Send it again if you still want to." : "\(ids.compactMap { room.agent($0)?.name }.formatted(.list(type: .and))) will answer when the team is done" : audience(ids)))).font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private func mine(_ color: NSColor) -> some View {
        if !message.text.isEmpty {
            let t = Markdown(text: message.text, people: compact ? room.agents : [], color: color)
            if compact { t } else {
                t.padding(.horizontal, 14).padding(.vertical, 9)
                    .background(message.only == nil ? Color.mine : Color.bubble, in: UnevenRoundedRectangle(topLeadingRadius: 17, bottomLeadingRadius: 17, bottomTrailingRadius: 5, topTrailingRadius: 17))
            }
        }
        if let files = message.attachments {
            VStack(alignment: compact ? .leading : .trailing, spacing: 6) {
                ForEach(files) { f in
                    Button { NSWorkspace.shared.open(URL(fileURLWithPath: f.path)) } label: { Thumbnail(file: f, height: 150).clipShape(RoundedRectangle(cornerRadius: 12)) }
                        .buttonStyle(.plain).help("Open \(f.name)")
                }
            }
        }
    }
}

/// A line from the app itself.
@MainActor func note<V: View>(_ text: String, struck: Bool = false, @ViewBuilder _ action: () -> V) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text(text).strikethrough(struck).textSelection(.enabled).multilineTextAlignment(.center)
        action()
    }
    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity)
}

struct MemoryNote: View {
    let change: MemoryChange
    let who: String
    @ObservedObject var memory: TeamMemory
    var body: some View {
        let undone = memory.entries.contains { $0.id == change.entry.id } == change.forgot
        note("\(who) \(change.forgot ? "forgot" : "will remember"): \(change.entry.text)", struck: undone) {
            if !undone {
                Button("Undo") { if change.forgot { memory.restore(change.entry) } else { memory.remove(change.entry.id) } }.controlSize(.small)
            }
        }
    }
}

struct LiveText: View {
    let live: LiveMessage
    let people: [Agent]
    let next: Agent?
    var mode: Mode = .coder
    var color = Color.secondary
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !live.text.isEmpty { Markdown(text: live.text, people: people) }
            if live.text.isEmpty || live.status != nil {
                HStack(spacing: 9) {
                    ThinkingDots(color: color)
                    Text((live.status ?? live.activity.last.map { friendly($0, mode) } ?? "Thinking") + (next.map { ". \($0.name) is next" } ?? ""))
                        .font(.system(size: 14)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }
}

struct Details: View {
    @ObservedObject var engine: RoomEngine
    var whisper: (Agent) -> Void = { _ in }
    @EnvironmentObject var store: Store
    @State private var showConnectors = false
    let pick: (Agent) -> Void
    private var room: Room { engine.room }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                section("People") {
                    ForEach(room.agents) { a in
                        let now = state(a)
                        HStack(alignment: .top, spacing: 8) {
                        Button { pick(a) } label: {
                            VStack(alignment: .leading, spacing: 1) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(a.name).foregroundStyle(a.color).fontWeight(.medium)
                                Text(a.role).foregroundStyle(.secondary)
                                Spacer(minLength: 4)
                                Text(now.text).foregroundStyle(now.urgent ? Color.attention : .secondary)
                            }
                            .lineLimit(1)
                            if room.way == .coder, let t = room.messages.last(where: { $0.agentID == a.id && $0.tools != nil })?.tools {
                                Text("Last had: \(t)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help("Mention \(a.name)")
                        Button { whisper(a) } label: { Image(systemName: "lock").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 16, height: 16).contentShape(Rectangle()) }
                            .buttonStyle(.plain).help("Chat with \(a.name) in private").accessibilityLabel("Private chat with \(a.name)")
                        }
                    }
                }
                section("Runs on") {
                    ForEach(room.agents) { PersonAI(engine: engine, agent: $0) }
                    if engine.isWorking { Text("You can switch when they've finished.").font(.caption).foregroundStyle(.secondary) }
                }
                if !store.connectors.isEmpty || !store.hub.names.isEmpty {
                    let on = room.connectors ?? [], count = on.filter(store.connectors.contains).count + store.hub.names.filter { !(room.toolsOff ?? []).contains($0) }.count
                    DisclosureGroup(isExpanded: $showConnectors) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(store.hub.names, id: \.self) { t in
                                Toggle(ToolsView.title(t), isOn: Binding(get: { !(room.toolsOff ?? []).contains(t) }, set: { engine.setTool(t, on: $0) })).toggleStyle(.checkbox)
                            }
                            if !store.connectors.isEmpty { Text("Only for agents on Claude").font(.caption).foregroundStyle(.secondary).padding(.top, 4) }
                            ForEach(store.connectors, id: \.self) { c in
                                Toggle(shortName(c), isOn: Binding(get: { on.contains(c) }, set: { engine.setConnector(c, on: $0) })).toggleStyle(.checkbox)
                            }
                            Text("Agents ask before using one, every time for anything that sends, shares, spends or changes.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    } label: {
                        HStack { Text("Connectors").font(.headline); Spacer(); Text(count == 0 ? "All off" : "\(count) on").foregroundStyle(.secondary) }
                    }
                }
                section("Mode") {
                    Picker("Mode", selection: Binding(get: { room.way }, set: { engine.setMode($0) })) { ForEach(Mode.allCases) { Text($0.name).tag($0) } }
                        .pickerStyle(.segmented).labelsHidden().disabled(engine.isWorking)
                    Text(engine.isWorking ? "You can switch when they've finished." : room.way.about).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                section("Options") {
                    HStack {
                        Text("Debate up to")
                        Spacer()
                        Picker("Debate length", selection: Binding(get: { room.maxRounds }, set: { engine.setMaxRounds($0) })) {
                            ForEach(1...6, id: \.self) { Text("\($0) round\($0 == 1 ? "" : "s")").tag($0) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    CopyButton(title: "Copy Whole Chat") { room.transcript }
                    Button("Open Project Folder") { openFolder(room) }
                    if !room.allowedTools.isEmpty { Button("Ask Again Before Using Tools") { engine.resetAllowedTools() } }
                }
            }
            .font(.callout)
            .padding(16)
        }
        .frame(width: 300, height: 480)
    }

    private func section<V: View>(_ title: String, @ViewBuilder _ content: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func state(_ a: Agent) -> (text: String, urgent: Bool) {
        if engine.approvals.contains(where: { $0.agentID == a.id }) { return ("needs your OK", true) }
        if let l = engine.live, l.agentID == a.id { return (l.text.isEmpty ? "thinking" : "talking", false) }
        // Where they stand since you last spoke.
        let recent = room.messages.suffix(from: room.messages.lastIndex { $0.kind == .user } ?? 0)
        switch recent.last(where: { $0.kind == .agent && $0.agentID == a.id })?.stance {
        case .agree: return ("agrees", false)
        case .disagree: return ("disagrees", true)
        default: return ("", false)
        }
    }
}

func shortName(_ connector: String) -> String { connector.replacingOccurrences(of: "claude.ai ", with: "") }

@MainActor func openFolder(_ room: Room) {
    try? FileManager.default.createDirectory(atPath: room.folder, withIntermediateDirectories: true)
    NSWorkspace.shared.open(URL(fileURLWithPath: room.folder))
}

/// What an agent is doing, without the technical names outside Coder.
func friendly(_ step: String, _ mode: Mode) -> String {
    if mode == .coder { return step }
    let pairs = [("Read ", mode == .work ? "Reading the documents" : "Looking at the project"), ("Search for ", mode == .work ? "Reading the documents" : "Looking at the project"),
                 ("Write ", mode == .work ? "Writing" : "Making it"), ("Edit ", mode == .work ? "Editing" : "Making changes"), ("Command", "Trying it out"),
                 ("Search the web", "Looking it up online"), ("Open ", "Reading a web page"), ("Look for a tool", "Getting ready"), ("Blocked", "Stopped by a safety check")]
    return pairs.first { step.hasPrefix($0.0) }?.1 ?? step
}

struct Steps: View {
    let activity: [String]
    var mode: Mode = .coder
    private var shown: [String] {
        activity.map { friendly($0, mode) }.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
    }
    @State private var open = false
    var body: some View {
        DisclosureGroup("\(shown.count) step\(shown.count == 1 ? "" : "s")", isExpanded: $open) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(shown.enumerated()), id: \.offset) { Text($1).lineLimit(2) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 3)
        }
        .font(.callout).foregroundStyle(.secondary)
    }
}

struct ApprovalCard: View {
    @ObservedObject var engine: RoomEngine
    let approval: PendingApproval
    /// Off for a moment so a double-click meant for something else can't approve a command.
    @State private var ready = false

    private var toolName: String {
        let p = approval.request.tool.components(separatedBy: "__")
        func clean(_ s: String) -> String { s.replacingOccurrences(of: "claude_ai_", with: "").replacingOccurrences(of: "_", with: " ") }
        return p.count >= 3 ? "\(clean(p[1])): \(clean(p[2...].joined(separator: " ")))" : approval.request.tool
    }
    /// What saying yes would let them see, in plain words.
    private func meaning(_ place: String) -> String {
        if place.contains("/.claude") { return "This is where Claude Code keeps its settings and records of your past sessions." }
        if place.contains("/Roundtable/rooms") || place.contains("/Roundtable/memory") { return "This is where Roundtable keeps your other chats and the team's memory." }
        return "This isn't part of the project. They could read what's in it, and what they read is sent to \(engine.room.agent(approval.agentID)?.ai?.name ?? "Claude")."
    }
    private var mode: Mode { engine.room.way }
    @State private var showDetail = false
    /// For people who don't code: what yes means, and what to do when unsure.
    private var plainly: String? {
        guard mode != .coder else { return nil }
        let unsure = " Not sure? Choose Don't Allow and they'll find another way."
        switch approval.request.tool {
        case "SandboxNetworkAccess": return "They're trying to get or send something online. Say yes only if you know this site." + unsure
        case "Bash": return approval.request.outside ? "This would let them do something on your Mac outside this project, where a mistake could matter." + unsure : "It's a step in building your project." + unsure
        case "WebFetch": return "They'd only read the page." + unsure
        default: return nil
        }
    }
    private var question: String {
        let who = engine.room.agent(approval.agentID)?.name ?? "An agent"
        if mode != .coder {
            switch approval.request.tool {
            case "SandboxNetworkAccess": return "\(who) wants to connect to \(approval.request.host ?? "a site")"
            case "Bash": return approval.request.outside ? "\(who) wants more access to your Mac" : "\(who) wants to do something on your Mac"
            default: break
            }
        }
        switch approval.request.tool {
        case "SandboxNetworkAccess": return "\(who)'s command needs to reach \(approval.request.host ?? "a site")"
        case "Bash": return "\(who) wants to run a command" + (approval.request.outside ? " outside the sandbox" : "")
        case "WebFetch": return "\(who) wants to open a page on \(approval.request.host ?? "the web")"
        case "Read", "Glob", "Grep": return "\(who) wants to look outside the project folder"
        case "WebSearch": return "\(who) wants to search the web"
        case "Write", "Edit": return "\(who) wants to change a file"
        default: return "\(who) wants to use \(toolName)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(question).fontWeight(.semibold)
            if let p = approval.request.place { Text(meaning(p)).foregroundStyle(.secondary) }
            if let plainly { Text(plainly).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            if approval.request.outside, mode == .coder { Text("It could reach the internet and files outside the project.").foregroundStyle(.secondary) }
            if plainly != nil { Button(showDetail ? "Hide the exact details" : "Show the exact details") { showDetail.toggle() }.buttonStyle(.link) }
            if plainly == nil || showDetail { ScrollView {
                Text(approval.request.detail).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 130).fixedSize(horizontal: false, vertical: true) }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button { engine.answer(approval, allow: true) } label: { Text("Allow Once").fontWeight(.semibold) }
                    Button("Don't Allow") { engine.answer(approval, allow: false) }
                }
                if approval.request.rememberKey != nil {
                    Button(approval.request.host.map { "Always allow \($0) in this chat" } ?? "Always allow in this chat") {
                        engine.answer(approval, allow: true, always: true)
                    }
                    .buttonStyle(.link)
                }
            }
            .disabled(!ready)
        }
        .task { try? await Task.sleep(for: .milliseconds(800)); ready = true }
        .padding(14).background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct CopyButton: View {
    let title: String
    var icon = false
    let text: () -> String
    @State private var copied = false
    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text(), forType: .string)
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.2)); copied = false }
        } label: {
            if icon { Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.callout).foregroundStyle(.secondary) } else { Text(copied ? "Copied" : title) }
        }
        .modifier(PlainIf(on: icon)).help(title).accessibilityLabel(title)
    }
    private struct PlainIf: ViewModifier {
        let on: Bool
        func body(content: Content) -> some View { if on { content.buttonStyle(.plain) } else { content } }
    }
}

struct Thumbnail: View {
    let file: Attachment
    let height: CGFloat
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFit() } else { Color.primary.opacity(0.06).aspectRatio(1.4, contentMode: .fit) }
        }
        .overlay(alignment: .bottomLeading) {
            if let d = file.duration {
                Label(Attachment.clock(d), systemImage: "play.fill").font(.caption2).foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2).background(.black.opacity(0.6)).padding(4)
            }
        }
        .frame(maxWidth: height * 2, maxHeight: height, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        .task { image = file.frames.first.flatMap { NSImage(contentsOfFile: $0) } }
        .accessibilityElement(children: .ignore).accessibilityLabel("\(file.isVideo ? "Video" : "Photo"), \(file.name)")
    }
}

extension Room {
    /// The chat as plain text, for pasting elsewhere.
    var transcript: String {
        let aside = messages.filter { $0.only != nil }.count
        return messages.compactMap { m in
            if m.only != nil { return nil }
            let files = (m.attachments ?? []).map { "[\($0.name)]" }
            let body = ([m.text] + files).filter { !$0.isEmpty }.joined(separator: "\n")
            switch m.kind {
            case .user: return "\(m.guest ?? "You"): \(body)"
            case .agent: return "\(agent(m.agentID)?.name ?? "Agent"): \(body)"
            case .plan: return "\(agent(m.agentID)?.name ?? "Agent") (the plan):\n\(body)"
            case .notice, .error: return "(\(body))"
            }
        }.joined(separator: "\n\n") + (aside == 0 ? "" : "\n\n(\(aside) private message\(aside == 1 ? "" : "s") left out)")
    }
}

/// Light Markdown (paragraphs, headings, bullets, fenced code) as one block of text, so a selection can run across the whole message.
struct Markdown: View {
    let text: String
    /// People whose @mentions get their own color.
    var people: [Agent] = []
    var weight: NSFont.Weight = .regular
    var color: NSColor = .labelColor

    var body: some View {
        MessageText(string: styled)
            .alignmentGuide(.firstTextBaseline) { _ in NSFont.systemFont(ofSize: 14).ascender }
    }

    private var styled: NSAttributedString {
        let out = NSMutableAttributedString()
        var code: [String]?
        func add(_ s: NSAttributedString, before: CGFloat = 8, indent: CGFloat = 0, hang: CGFloat = 0, block: NSTextBlock? = nil) {
            let p = NSMutableParagraphStyle()
            p.lineSpacing = 3; p.paragraphSpacingBefore = out.length == 0 || block != nil ? 0 : before
            p.firstLineHeadIndent = indent; p.headIndent = indent + hang
            if hang > 0 { p.tabStops = [NSTextTab(textAlignment: .left, location: indent + hang)] }
            if let block { p.textBlocks = [block] }
            if out.length > 0 { out.append(NSAttributedString(string: "\n", attributes: out.attributes(at: out.length - 1, effectiveRange: nil))) }
            let m = NSMutableAttributedString(attributedString: s)
            m.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: m.length))
            out.append(m)
        }
        func flush() {
            guard let c = code else { return }
            code = nil
            let b = NSTextBlock()
            b.backgroundColor = color.withAlphaComponent(0.06)
            b.setContentWidth(100, type: .percentageValueType)
            b.setWidth(8, type: .absoluteValueType, for: .padding)
            b.setWidth(6, type: .absoluteValueType, for: .margin, edge: .minY)
            for l in c { add(NSAttributedString(string: l.isEmpty ? " " : l, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular), .foregroundColor: color]), block: b) }
        }
        for l in text.components(separatedBy: "\n") {
            let t = l.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") { if code == nil { code = [] } else { flush() }; continue }
            if code != nil { code?.append(l); continue }
            if t.isEmpty { continue }
            let deep = CGFloat(l.prefix { $0 == " " }.count) * 5
            if t.hasPrefix("#") { add(inline(t.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces), .semibold), before: 12) }
            else if t.hasPrefix("- ") || t.hasPrefix("* ") {
                let m = NSMutableAttributedString(string: "•\t", attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: color])
                m.append(inline(String(t.dropFirst(2)), weight)); add(m, indent: deep, hang: 14)
            } else { add(inline(t, weight)) }
        }
        flush()
        return out
    }

    private func inline(_ s: String, _ weight: NSFont.Weight) -> NSAttributedString {
        let parsed = (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let i = run.inlinePresentationIntent ?? []
            var font = i.contains(.code) ? NSFont.monospacedSystemFont(ofSize: 13, weight: weight) : NSFont.systemFont(ofSize: 14, weight: i.contains(.stronglyEmphasized) ? .bold : weight)
            if i.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            var a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            if i.contains(.strikethrough) { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let u = run.link { a[.link] = u }
            out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: a))
        }
        for p in people {
            guard let re = try? NSRegularExpression(pattern: "@" + NSRegularExpression.escapedPattern(for: p.name) + "\\b", options: .caseInsensitive) else { continue }
            for m in re.matches(in: out.string, range: NSRange(location: 0, length: out.length)) {
                out.addAttributes([.foregroundColor: NSColor(p.color), .font: NSFont.systemFont(ofSize: 14, weight: .semibold)], range: m.range)
            }
        }
        return out
    }
}

private struct MessageText: NSViewRepresentable {
    let string: NSAttributedString

    func makeNSView(context: Context) -> NSTextView {
        let v = NSTextView(usingTextLayoutManager: false)
        v.isEditable = false; v.isSelectable = true; v.drawsBackground = false
        v.textContainerInset = .zero; v.textContainer?.lineFragmentPadding = 0
        v.textContainer?.widthTracksTextView = true
        v.isVerticallyResizable = false; v.isHorizontallyResizable = false
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return v
    }

    func updateNSView(_ v: NSTextView, context: Context) {
        // Keep the selection while a message is still streaming in.
        guard let s = v.textStorage, !s.isEqual(to: string) else { return }
        let kept = v.selectedRange()
        s.setAttributedString(string)
        if NSMaxRange(kept) <= s.length { v.setSelectedRange(kept) }
    }

    func sizeThatFits(_ p: ProposedViewSize, nsView v: NSTextView, context: Context) -> CGSize? {
        let w = p.width.map { $0.isFinite ? max($0, 20) : 600 } ?? 600
        let storage = NSTextStorage(attributedString: string), layout = NSLayoutManager(), box = NSTextContainer(size: CGSize(width: w, height: .greatestFiniteMagnitude))
        box.lineFragmentPadding = 0
        layout.addTextContainer(box); storage.addLayoutManager(layout); layout.ensureLayout(for: box)
        let used = layout.usedRect(for: box)
        return CGSize(width: min(w, ceil(used.width) + 1), height: ceil(used.height))
    }
}
