import Foundation

/// What a chat knows about undoing its latest build. The copies themselves are in `ProjectCopy`.
public struct Backup: Codable, Equatable {
    /// When the build ended, however it ended. Files newer than this were changed by someone else.
    public var ended: Date?
    /// False when the build was stopped or failed partway.
    public var complete = false
    /// True while the project is back to how it was before the build.
    public var undone = false
}

/// Two copies of a project, from before a build and from after it, and moving the project between them.
/// Git's own records and installed packages are left alone.
struct ProjectCopy {
    enum Side: String { case before, after }
    enum Problem: LocalizedError {
        case tooBig, missing, overlap, unfinished(String)
        var errorDescription: String? {
            switch self {
            case .tooBig: return "The project is too big to keep a copy of."
            case .missing: return "The project folder or its saved copy is missing."
            case .overlap: return "The project folder contains Roundtable's own files."
            case .unfinished(let why): return "Not every file could be put back. Nothing is lost: press the button again to return to how it was. (\(why))"
            }
        }
    }
    struct Entry: Equatable { let type: FileAttributeType, size: Int, mode: Int, modified: Date }

    let project: String
    let store: URL
    /// The folder's real location: a link to a folder looks empty when listed.
    init(project: String, store: URL) { self.project = URL(fileURLWithPath: project).resolvingSymlinksInPath().path; self.store = store }

    static let maxFiles = 20_000, maxBytes = 2_000_000_000
    static let ignored: Set<String> = [".DS_Store"]
    private static let temp = ".roundtable-undo-"

    private func path(_ s: Side) -> String { store.appendingPathComponent(s.rawValue).path }
    func has(_ s: Side) -> Bool { FileManager.default.fileExists(atPath: path(s)) }

    /// Everything in a folder by relative path, hidden files too. Links are listed, never followed.
    static func entries(_ folder: String, limited: Bool = false) throws -> [String: Entry] {
        var dir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &dir), dir.boolValue, let e = FileManager.default.enumerator(atPath: folder) else { throw Problem.missing }
        var out: [String: Entry] = [:], bytes = 0
        while let p = e.nextObject() as? String {
            let a = e.fileAttributes ?? [:], name = (p as NSString).lastPathComponent
            guard let type = a[.type] as? FileAttributeType else { continue }
            if type == .typeDirectory, ProjectFiles.skipped.contains(name) { e.skipDescendants(); continue }
            guard [.typeRegular, .typeDirectory, .typeSymbolicLink].contains(type), !ignored.contains(name), !name.hasPrefix(temp) else { continue }
            let size = type == .typeRegular ? (a[.size] as? Int ?? 0) : 0
            bytes += size
            out[p] = Entry(type: type, size: size, mode: (a[.posixPermissions] as? Int) ?? 0o644, modified: (a[.modificationDate] as? Date) ?? .distantPast)
            if limited, out.count > maxFiles || limited && bytes > maxBytes { throw Problem.tooBig }
        }
        return out
    }

    /// Copies the project as it is now. The previous copy is only replaced once the new one is complete.
    func save(_ side: Side, limited: Bool = false) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: store, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if (store.resolvingSymlinksInPath().path + "/").hasPrefix(project + "/") { throw Problem.overlap }
        let new = store.appendingPathComponent("\(side.rawValue).new").path
        try? fm.removeItem(atPath: new)
        do {
            let all = try Self.entries(project, limited: limited)
            try fm.createDirectory(atPath: new, withIntermediateDirectories: true)
            for (p, e) in all.sorted(by: { $0.key < $1.key }) {
                if e.type == .typeDirectory { try fm.createDirectory(atPath: new + "/" + p, withIntermediateDirectories: true) }
            }
            // On the Mac's own disk this shares storage with the original, so it's quick and takes almost no space.
            for (p, e) in all where e.type != .typeDirectory { try fm.copyItem(atPath: project + "/" + p, toPath: new + "/" + p) }
        } catch { try? fm.removeItem(atPath: new); throw error }
        try? fm.removeItem(atPath: path(side))
        try fm.moveItem(atPath: new, toPath: path(side))
    }

    /// Makes the project match a copy. Files that already match aren't touched.
    func restore(_ side: Side) throws {
        let fm = FileManager.default, from = path(side)
        let want = try Self.entries(from), have = try Self.entries(project)
        do {
            // Whatever shouldn't be there goes first, the deepest first, so every folder left on the way to a file is a real one.
            for (p, e) in have.sorted(by: { $0.key.count > $1.key.count }) where want[p]?.type != e.type {
                if e.type == .typeDirectory {
                    // Stays if it still holds something that isn't ours to remove, such as installed packages.
                    if rmdir(project + "/" + p) != 0, errno != ENOTEMPTY { throw Problem.unfinished(p) }
                } else if unlink(project + "/" + p) != 0 { throw Problem.unfinished(p) }
            }
            for (p, e) in want.sorted(by: { $0.key.count < $1.key.count }) where e.type == .typeDirectory && have[p]?.type != .typeDirectory {
                try fm.createDirectory(atPath: project + "/" + p, withIntermediateDirectories: true)
            }
            for (p, e) in want where e.type != .typeDirectory {
                let there = project + "/" + p, saved = from + "/" + p
                if let h = have[p], h.type == e.type, same(h, e, there, saved) { continue }
                let t = ((there as NSString).deletingLastPathComponent as NSString).appendingPathComponent(Self.temp + UUID().uuidString)
                do {
                    try fm.copyItem(atPath: saved, toPath: t)
                    if rename(t, there) != 0 { throw Problem.unfinished(p) }
                } catch { unlink(t); throw error }
            }
        } catch let e as Problem { throw e } catch { throw Problem.unfinished(error.localizedDescription) }
    }

    private func same(_ a: Entry, _ b: Entry, _ x: String, _ y: String) -> Bool {
        if a.type == .typeSymbolicLink {
            return (try? FileManager.default.destinationOfSymbolicLink(atPath: x)) == (try? FileManager.default.destinationOfSymbolicLink(atPath: y))
        }
        return a.size == b.size && a.mode == b.mode && FileManager.default.contentsEqual(atPath: x, andPath: y)
    }

    /// Files somebody changed or added since a moment.
    func changed(since: Date) -> [String] {
        ((try? Self.entries(project)) ?? [:]).filter { $0.value.type == .typeRegular && $0.value.modified > since.addingTimeInterval(1) }.map(\.key).sorted()
    }
}

/// Lets `EngineCheck` try the copies on their own.
public struct UndoProbe {
    let c: ProjectCopy
    public init(project: String, store: URL) { c = ProjectCopy(project: project, store: store) }
    private func run(_ f: () throws -> Void) -> String? { do { try f(); return nil } catch { return error.localizedDescription } }
    public func save(_ side: String) -> String? { run { try c.save(.init(rawValue: side)!) } }
    public func restore(_ side: String) -> String? { run { try c.restore(.init(rawValue: side)!) } }
    public func listing(_ folder: String) -> [String] { ((try? ProjectCopy.entries(folder)) ?? [:]).keys.sorted() }
}
