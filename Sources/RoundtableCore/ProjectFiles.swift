import Foundation

/// Reads the project folder for the Files, Changes and Preview panes.
public enum ProjectFiles {
    public struct Item: Identifiable, Hashable, Sendable {
        public let path: String, size: Int, modified: Date
        public var id: String { path }
    }
    public struct Change: Identifiable, Sendable {
        public enum Kind: Sendable { case added, edited, removed }
        public struct Line: Sendable { public let mark: Character, text: String }
        public let path: String, kind: Kind, plus: Int, minus: Int, lines: [Line]
        public var id: String { path }
    }
    struct Snapshot: Codable { var text: [String: String]; var other: [String: Date] }

    static let skipped: Set<String> = ["node_modules", ".git", ".build", "DerivedData", ".next", ".venv", "venv", "__pycache__"]
    static let maxText = 200_000

    /// Up to 1000 files, leaving out hidden ones and installed packages.
    public static func list(_ folder: String) -> [Item] {
        // The real location, so names line up with what the system reports back.
        guard let real = realpath(folder, nil) else { return [] }
        let root = URL(fileURLWithPath: String(cString: real)); free(real)
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var out: [Item] = []
        for case let u as URL in e {
            guard let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]) else { continue }
            if v.isDirectory == true { if skipped.contains(u.lastPathComponent) { e.skipDescendants() }; continue }
            guard v.isRegularFile == true else { continue }
            let full = u.path, base = full.hasPrefix(root.path + "/") ? root.path : (root.path as NSString).resolvingSymlinksInPath
            guard full.hasPrefix(base + "/") else { continue }
            out.append(Item(path: String(full.dropFirst(base.count + 1)), size: v.fileSize ?? 0, modified: v.contentModificationDate ?? .distantPast))
            if out.count == 1000 { break }
        }
        return out.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// Nil for pictures, very large files and anything else that isn't text.
    public static func text(_ folder: String, _ path: String) -> String? {
        let u = URL(fileURLWithPath: folder).appendingPathComponent(path)
        guard let size = try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxText, let d = try? Data(contentsOf: u), !d.contains(0) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// The document worked on most recently.
    public static func latest(_ items: [Item]) -> String? {
        items.filter { ($0.path as NSString).pathExtension.lowercased() == "html" }.max { $0.modified < $1.modified }?.path
    }

    /// The page a browser would open first.
    public static func page(_ items: [Item]) -> String? {
        let html = items.map(\.path).filter { ["html", "htm"].contains(($0 as NSString).pathExtension.lowercased()) }
        func depth(_ p: String) -> Int { p.split(separator: "/").count }
        let index = html.filter { ($0 as NSString).lastPathComponent.lowercased() == "index.html" }
        // In a project that gets compiled, the finished build beats the source it came from.
        return (items.contains { $0.path == "package.json" } ? index : []).first { ["dist/index.html", "build/index.html", "out/index.html"].contains($0) } ?? index.min { depth($0) < depth($1) } ?? html.min { depth($0) < depth($1) }
    }

    static func snapshot(_ folder: String, to file: URL) {
        var s = Snapshot(text: [:], other: [:])
        for i in list(folder) { if let t = text(folder, i.path) { s.text[i.path] = t } else { s.other[i.path] = i.modified } }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? JSONEncoder().encode(s).write(to: file, options: .atomic)
    }

    /// What's different since the build started. Nil if there's nothing to compare with.
    public static func changes(_ folder: String, since file: URL) -> [Change]? {
        guard let d = FileManager.default.contents(atPath: file.path), let old = try? JSONDecoder().decode(Snapshot.self, from: d) else { return nil }
        let now = list(folder)
        var out: [Change] = []
        for i in now {
            let before = old.text[i.path], after = text(folder, i.path)
            if let after {
                if before == after { continue }
                let lines = diff(before ?? "", after)
                out.append(Change(path: i.path, kind: before == nil && old.other[i.path] == nil ? .added : .edited,
                                  plus: lines.filter { $0.mark == "+" }.count, minus: lines.filter { $0.mark == "-" }.count, lines: lines))
            } else if let was = old.other[i.path] {
                if abs(was.timeIntervalSince(i.modified)) > 1 { out.append(Change(path: i.path, kind: .edited, plus: 0, minus: 0, lines: [])) }
            } else { out.append(Change(path: i.path, kind: before == nil ? .added : .edited, plus: 0, minus: 0, lines: [])) }
        }
        let here = Set(now.map(\.path))
        for p in (Array(old.text.keys) + Array(old.other.keys)).sorted() where !here.contains(p) {
            let lines = old.text[p].map { diff($0, "") } ?? []
            out.append(Change(path: p, kind: .removed, plus: 0, minus: lines.count, lines: lines))
        }
        return out
    }

    /// Changed lines with three unchanged ones around them; "…" marks a gap.
    static func diff(_ a: String, _ b: String) -> [Change.Line] {
        func split(_ s: String) -> [String] {
            var l = s.components(separatedBy: "\n"); if l.last == "" { l.removeLast() }; return l
        }
        let x = split(a), y = split(b)
        // Very different large files would take too long to line up.
        if x.count * y.count > 9_000_000 { return x.map { .init(mark: "-", text: $0) } + y.map { .init(mark: "+", text: $0) } }
        let d = y.difference(from: x)
        var gone = Set<Int>(), new = Set<Int>()
        for c in d { switch c { case .remove(let o, _, _): gone.insert(o); case .insert(let o, _, _): new.insert(o) } }
        var all: [Change.Line] = [], i = 0, j = 0
        while i < x.count || j < y.count {
            if i < x.count, gone.contains(i) { all.append(.init(mark: "-", text: x[i])); i += 1 }
            else if j < y.count, new.contains(j) { all.append(.init(mark: "+", text: y[j])); j += 1 }
            else { all.append(.init(mark: " ", text: y[j])); i += 1; j += 1 }
        }
        var keep = Set<Int>()
        for (n, l) in all.enumerated() where l.mark != " " { for k in max(0, n - 3)...min(all.count - 1, n + 3) { keep.insert(k) } }
        var out: [Change.Line] = [], last = -1
        for n in keep.sorted() { if n != last + 1 { out.append(.init(mark: "…", text: "")) }; out.append(all[n]); last = n }
        return out
    }
}
