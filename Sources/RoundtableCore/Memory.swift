import Foundation

public struct MemoryEntry: Codable, Identifiable, Hashable {
    public var id = UUID()
    /// What agents call it when they want to forget it.
    public var number: Int
    public var text: String
    /// Who noted it. Nil when the user wrote it.
    public var by: String?
    public var date = Date()
}

/// What a message in the chat says about a change to memory, so it can be undone right there.
public struct MemoryChange: Codable, Hashable {
    public var entry: MemoryEntry
    public var forgot: Bool
}

/// Notes the whole team shares across chats. Kept in one readable file the user can edit from the Memory window.
@MainActor
public final class TeamMemory: ObservableObject {
    @Published public private(set) var entries: [MemoryEntry] = []
    @Published public var enabled: Bool { didSet { defaults.set(!enabled, forKey: "memoryOff") } }
    @Published public private(set) var problem: String?
    public nonisolated static let limit = 100, maxLength = 300

    private let file: URL
    private let defaults: UserDefaults
    private var next = 1

    init(file: URL, defaults: UserDefaults) {
        self.file = file; self.defaults = defaults
        enabled = !defaults.bool(forKey: "memoryOff")
        guard let d = FileManager.default.contents(atPath: file.path) else { return }
        do { entries = try JSONDecoder().decode([MemoryEntry].self, from: d) } catch {
            // Keep the unreadable file instead of writing over it.
            try? FileManager.default.moveItem(at: file, to: file.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json"))
            problem = "The saved memory couldn't be read, so this is a fresh start. The old file is still in \(file.deletingLastPathComponent().path)."
        }
        next = (entries.map(\.number).max() ?? 0) + 1
    }

    /// Nil when there's nothing new to save or no room for it.
    @discardableResult
    public func add(_ raw: String, by: String?) -> MemoryEntry? {
        let text = String(raw.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces).prefix(Self.maxLength))
        guard !text.isEmpty, entries.count < Self.limit, !entries.contains(where: { $0.text.caseInsensitiveCompare(text) == .orderedSame }) else { return nil }
        let e = MemoryEntry(number: next, text: text, by: by)
        next += 1; entries.append(e); save()
        return e
    }

    public func remove(_ id: UUID) { entries.removeAll { $0.id == id }; save() }
    public func removeAll() { entries = []; save() }
    public func restore(_ e: MemoryEntry) {
        guard !entries.contains(where: { $0.id == e.id }) else { return }
        entries.append(e); entries.sort { $0.number < $1.number }; save()
    }
    public func edit(_ id: UUID, _ text: String) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].text = String(text.prefix(Self.maxLength)); save()
    }
    func entry(_ number: Int) -> MemoryEntry? { entries.first { $0.number == number } }

    private func save() {
        do {
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            try enc.encode(entries).write(to: file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            problem = nil
        } catch { problem = "Memory couldn't be saved: \(error.localizedDescription)" }
    }
}
