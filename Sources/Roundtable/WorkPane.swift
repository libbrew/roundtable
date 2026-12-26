import SwiftUI
import WebKit
import RoundtableCore

/// The project beside the chat: what's being built, how it looks, and what changed.
struct WorkPane: View {
    enum Tab: String, CaseIterable, Identifiable { case preview = "Preview", files = "Files", changes = "Changes"; var id: String { rawValue } }

    @ObservedObject var engine: RoomEngine
    @State private var tab: Tab = .preview
    @State private var items: [ProjectFiles.Item] = []
    @State private var changes: [ProjectFiles.Change]?
    @State private var page: String?
    @State private var online = false
    @State private var wordFailed = false
    @State private var reload = 0
    @Environment(\.accessibilityReduceMotion) private var still

    private var room: Room { engine.room }
    private var pages: [String] { items.map(\.path).filter { ["html", "htm"].contains(($0 as NSString).pathExtension.lowercased()) } }
    private var shown: String? { page.flatMap { pages.contains($0) ? $0 : nil } ?? (room.way == .work ? ProjectFiles.latest(items) : ProjectFiles.page(items)) }

    var body: some View {
        VStack(spacing: 0) {
            if !room.tasks.isEmpty { steps; Divider() }
            bar
            switch tab {
            case .preview: preview
            case .files: FileBrowser(folder: room.folder, items: items)
            case .changes: ChangeList(changes: changes)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await watch() }
        .onChange(of: room.way) { if !tabs.contains(tab) { tab = .preview } }
        .alert("Couldn't make the Word file", isPresented: $wordFailed) { Button("OK") {} }
    }

    /// Looks at the folder every second and a half; the page reloads when something in it changed.
    private func watch() async {
        let (folder, since) = (room.folder, engine.snapshotFile)
        var first = true
        while !Task.isCancelled {
            let now = await Task.detached { ProjectFiles.list(folder) }.value
            if first || now != items {
                let diff = await Task.detached { ProjectFiles.changes(folder, since: since) }.value
                items = now; changes = diff; first = false; reload += 1
            }
            try? await Task.sleep(for: .milliseconds(1500))
        }
    }

    private var steps: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(Array(room.tasks.enumerated()), id: \.offset) { i, t in
                    let done = i < (room.built ?? 0), now = room.phase == .building && i == room.built
                    step(t.title, full: t.text, who: room.agent(t.agentID), state: done ? "done" : now ? "working" : "waiting", now: now)
                    Divider()
                }
                step(room.way == .coder ? "Review" : "Final check", full: "Everyone else checks the result", who: nil, state: room.phase == .reviewing ? "happening now" : engine.isWorking || room.phase == .awaitingApproval ? "waiting" : "done", now: room.phase == .reviewing)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func step(_ title: String, full: String, who: Agent?, state: String, now: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
            Text(plain(title)).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            (Text(who?.name ?? "Everyone").foregroundStyle(who?.color ?? .primary) + Text(", \(state)").foregroundStyle(.secondary)).font(.callout).contentTransition(.identity)
            }
            Spacer(minLength: 0)
            if state == "done" {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 14)).foregroundStyle(.green)
                    .transition(still ? .opacity : .scale(scale: 0.2).combined(with: .opacity)).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10).frame(width: 200, alignment: .leading)
        .background(now ? Color.primary.opacity(0.08) : .clear).help(full)
        .animation(still ? .easeOut(duration: 0.2) : .spring(duration: 0.45, bounce: 0.45), value: state)
        .accessibilityElement(children: .combine)
    }

    /// What changed line by line only means something to people who read code.
    private var tabs: [Tab] { room.way == .coder ? Tab.allCases : [.preview, .files] }
    private func label(_ t: Tab) -> String {
        switch t {
        case .preview: return room.way == .work ? "Document" : "Preview"
        case .files: return "Files"
        case .changes: return (changes ?? []).isEmpty ? "Changes" : "Changes (\(changes!.count))"
        }
    }

    private func saveAsWord(_ path: String) {
        let from = URL(fileURLWithPath: room.folder).appendingPathComponent(path), p = NSSavePanel()
        p.nameFieldStringValue = from.deletingPathExtension().lastPathComponent + ".docx"
        guard p.runModal() == .OK, let to = p.url else { return }
        Task {
            // The Mac's own converter. It's told not to load anything the document links to.
            let ok = await Task.detached { () -> Bool in
                let x = Process(); x.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
                x.arguments = ["-convert", "docx", "-noload", "-output", to.path, from.path]
                guard (try? x.run()) != nil else { return false }
                x.waitUntilExit(); return x.terminationStatus == 0
            }.value
            if ok { NSWorkspace.shared.activateFileViewerSelecting([to]) } else { wordFailed = true }
        }
    }

    private var bar: some View {
        HStack(spacing: 12) {
            Picker("Show", selection: $tab) {
                ForEach(tabs) { t in Text(label(t)).tag(t) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Spacer(minLength: 0)
            if tab == .preview, let shown {
                if pages.count > 1 {
                    Picker("Page", selection: Binding(get: { shown }, set: { page = $0 })) { ForEach(pages, id: \.self) { Text(room.way == .work ? ($0 as NSString).deletingPathExtension : $0).tag($0) } }.labelsHidden().frame(maxWidth: 180)
                }
                if room.way == .work { Button("Save as Word…") { saveAsWord(shown) } } else {
                Toggle("Internet", isOn: $online).toggleStyle(.checkbox)
                    .help("Off, the preview can't load anything from the web or send anything out. Turn it on if the app needs it.")
                Button("Open in Browser") { NSWorkspace.shared.open(URL(fileURLWithPath: room.folder).appendingPathComponent(shown)) }
                }
            }
            UndoButton(engine: engine)
            Button("Open Folder") { openFolder(room) }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }

    @ViewBuilder private var preview: some View {
        if let shown {
            WebPreview(folder: room.folder, page: shown, chat: room.id, online: online, reload: reload)
                .id(online).clipShape(RoundedRectangle(cornerRadius: 8)).padding([.horizontal, .bottom], 14)
        } else {
            VStack(spacing: 6) {
                Text(engine.isWorking ? "Nothing to show yet" : room.way == .work ? "No documents yet" : "No web page in this project").font(.title3.weight(.semibold))
                Text(room.way == .work ? "Documents appear here as soon as they're written." : engine.isWorking ? "The app appears here as soon as there's a page to open." : "The preview shows web pages. For anything else, look in Files or open the folder.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 340)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Puts the project back to before the latest build, or brings the build back.
struct UndoButton: View {
    @ObservedObject var engine: RoomEngine
    @EnvironmentObject var store: Store
    @State private var asking = false
    @State private var edited: [String] = []
    @State private var problem: String?

    private var thing: String { engine.room.way == .work ? "work" : "build" }

    var body: some View {
        if let b = engine.room.backup, !engine.isWorking {
            let busy = store.busyElsewhere(engine)
            Button(b.undone ? "Bring \(thing.capitalized) Back" : "Undo \(thing.capitalized)…") {
                if b.undone { go() } else { Task { edited = await engine.changedSinceBuild(); asking = true } }
            }
            .disabled(busy)
            .help(busy ? "Another chat is working in this folder" : b.undone ? "Put back what the team made" : "Put the project back to how it was before the team started")
            .alert("Undo this \(thing)?", isPresented: $asking) {
                Button("Undo", role: .destructive, action: go)
                Button("Cancel", role: .cancel) {}
            } message: { Text(warning) }
            .alert("That didn't work", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK") {}
            } message: { Text(problem ?? "") }
        }
    }

    private var warning: String {
        var t = "The project goes back to how it was before the team started. You can bring it back until the next build."
        if !edited.isEmpty {
            let names = edited.prefix(3).joined(separator: ", ") + (edited.count > 3 ? " and \(edited.count - 3) more" : "")
            t += "\n\nThis also undoes changes made since then: \(names)."
        }
        return t
    }

    private func go() { Task { problem = await engine.undoBuild() } }
}

struct FileBrowser: View {
    let folder: String
    let items: [ProjectFiles.Item]
    @State private var picked: String?

    var body: some View {
        if items.isEmpty { Text("No files yet").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) } else {
            HStack(spacing: 0) {
                List(items, selection: $picked) { Text($0.path).lineLimit(1).truncationMode(.middle).help($0.path) }.frame(width: 220).scrollContentBackground(.hidden)
                Divider()
                if let i = items.first(where: { $0.path == picked }) {
                    let url = URL(fileURLWithPath: folder).appendingPathComponent(i.path)
                    // Only documents open from here; anything that could run is shown in Finder instead.
                    let safe = ["html", "htm", "csv", "txt", "md", "pdf", "rtf", "docx", "png", "jpg", "jpeg", "gif", "webp"].contains(url.pathExtension.lowercased())
                    VStack(spacing: 0) {
                        HStack { Text(i.path).lineLimit(1).truncationMode(.middle); Spacer(); Button(safe ? "Open" : "Show in Finder") { if safe { NSWorkspace.shared.open(url) } else { NSWorkspace.shared.activateFileViewerSelecting([url]) } } }.padding(.horizontal, 12).padding(.vertical, 7)
                        Divider()
                        content(i)
                    }
                } else { hint("Pick a file to read it") }
            }
            .overlay(alignment: .top) { Divider() }
        }
    }

    @ViewBuilder private func content(_ i: ProjectFiles.Item) -> some View {
        let url = URL(fileURLWithPath: folder).appendingPathComponent(i.path)
        if let t = ProjectFiles.text(folder, i.path) { CodeText(string: NSAttributedString(string: t, attributes: CodeText.style)) }
        else if let image = NSImage(contentsOf: url) { Image(nsImage: image).resizable().scaledToFit().padding(20).frame(maxWidth: .infinity, maxHeight: .infinity) }
        else { VStack(spacing: 10) { Text("This file can't be shown here"); Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) } }.frame(maxWidth: .infinity, maxHeight: .infinity) }
    }
    private func hint(_ s: String) -> some View { Text(s).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
}

struct ChangeList: View {
    let changes: [ProjectFiles.Change]?
    @State private var picked: String?

    var body: some View {
        if let changes, !changes.isEmpty {
            HStack(spacing: 0) {
                List(changes, selection: $picked) { c in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.path).lineLimit(1).truncationMode(.middle).help(c.path)
                        Text(summary(c)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(width: 220).scrollContentBackground(.hidden)
                Divider()
                let c = changes.first { $0.path == picked } ?? changes[0]
                if c.lines.isEmpty { Text("Not a text file").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
                else { CodeText(string: styled(c)) }
            }
            .overlay(alignment: .top) { Divider() }
        } else {
            Text(changes == nil ? "Changes show up here once a build starts" : "Nothing has changed since the build started")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func summary(_ c: ProjectFiles.Change) -> String {
        let kind = c.kind == .added ? "New" : c.kind == .removed ? "Removed" : "Edited"
        guard !c.lines.isEmpty else { return kind }
        return kind + (c.plus > 0 ? ", \(c.plus) line\(c.plus == 1 ? "" : "s") added" : "") + (c.minus > 0 ? ", \(c.minus) removed" : "")
    }

    private func styled(_ c: ProjectFiles.Change) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for l in c.lines {
            var a = CodeText.style
            if l.mark == "+" { a[.backgroundColor] = NSColor.systemBlue.withAlphaComponent(0.2) }
            if l.mark == "-" { a[.backgroundColor] = NSColor.systemOrange.withAlphaComponent(0.22) }
            if l.mark == "…" { a[.foregroundColor] = NSColor.secondaryLabelColor }
            out.append(NSAttributedString(string: "\(l.mark) \(l.text)\n", attributes: a))
        }
        return out
    }
}

/// Scrollable code that stays quick with long files.
struct CodeText: NSViewRepresentable {
    static let style: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.labelColor]
    let string: NSAttributedString

    func makeNSView(context: Context) -> NSScrollView {
        let s = NSTextView.scrollableTextView(), t = s.documentView as! NSTextView
        t.isEditable = false; t.drawsBackground = false; s.drawsBackground = false
        t.textContainerInset = NSSize(width: 10, height: 10)
        return s
    }
    func updateNSView(_ s: NSScrollView, context: Context) {
        guard let t = s.documentView as? NSTextView, let store = t.textStorage, !store.isEqual(to: string) else { return }
        store.setAttributedString(string)
    }
}

/// Shows a page from the project. It can read only the project folder and stays offline unless the user says otherwise.
struct WebPreview: NSViewRepresentable {
    let folder: String, page: String
    let chat: UUID
    let online: Bool
    let reload: Int

    func makeCoordinator() -> Guard { Guard(online: online) }

    func makeNSView(context: Context) -> WKWebView {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = WKWebsiteDataStore(forIdentifier: chat)
        let w = WKWebView(frame: .zero, configuration: c)
        w.navigationDelegate = context.coordinator; w.uiDelegate = context.coordinator
        return w
    }

    func updateNSView(_ w: WKWebView, context: Context) {
        let root = URL(fileURLWithPath: folder).resolvingSymlinksInPath(), want = "\(page)#\(reload)", g = context.coordinator
        guard g.showing != want else { return }
        let same = g.showing?.hasPrefix(page + "#") == true
        g.showing = want
        g.ready(w) { if same, w.url != nil { w.reload() } else { w.loadFileURL(root.appendingPathComponent(page), allowingReadAccessTo: root) } }
    }

    @MainActor final class Guard: NSObject, WKNavigationDelegate, WKUIDelegate {
        var showing: String?
        private let online: Bool
        private var set = false
        init(online: Bool) { self.online = online }

        /// Nothing loads until the block on the internet is in place. If it can't be, nothing loads at all.
        func ready(_ w: WKWebView, _ go: @escaping () -> Void) {
            if online || set { go(); return }
            let rules = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},"#
                + ["file", "data", "blob", "about"].map { #"{"trigger":{"url-filter":"^\#($0):"},"action":{"type":"ignore-previous-rules"}}"# }.joined(separator: ",") + "]"
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "offline-preview-2", encodedContentRuleList: rules) { list, _ in
                MainActor.assumeIsolated {
                    guard let list else { w.loadHTMLString("<p style='font:14px -apple-system;padding:24px'>The preview couldn't be kept offline, so it wasn't opened. Use Open in Browser instead.</p>", baseURL: nil); return }
                    w.configuration.userContentController.add(list); self.set = true; go()
                }
            }
        }

        func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let u = a.request.url, let s = u.scheme, !["file", "about", "blob", "data"].contains(s) else { return .allow }
            // A link the user clicks opens in their browser; the page can't leave on its own.
            if a.navigationType == .linkActivated, ["http", "https", "mailto"].contains(s) { NSWorkspace.shared.open(u) }
            return online && a.targetFrame?.isMainFrame == false ? .allow : .cancel
        }

        func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage m: String, initiatedByFrame f: WKFrameInfo) async { _ = await ask(w, m, cancel: false) }
        func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage m: String, initiatedByFrame f: WKFrameInfo) async -> Bool { await ask(w, m, cancel: true) }
        func webView(_ w: WKWebView, runJavaScriptTextInputPanelWithPrompt p: String, defaultText d: String?, initiatedByFrame f: WKFrameInfo) async -> String? {
            let field = NSTextField(string: d ?? ""); field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
            return await ask(w, p, cancel: true, field: field) ? field.stringValue : nil
        }
        private func ask(_ w: WKWebView, _ text: String, cancel: Bool, field: NSTextField? = nil) async -> Bool {
            guard let win = w.window else { return false }
            let a = NSAlert(); a.messageText = "The preview says"; a.informativeText = String(text.prefix(1000)); a.accessoryView = field
            a.addButton(withTitle: "OK"); if cancel { a.addButton(withTitle: "Cancel") }
            return await a.beginSheetModal(for: win) == .alertFirstButtonReturn
        }
    }
}
