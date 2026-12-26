import Foundation
import Security

/// Which AI an agent runs on. An agent without one runs on Claude Code.
public struct AIChoice: Codable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
    /// Only for showing who wrote something: an agent on Claude has no choice set.
    public static let claude = AIChoice(id: "claude", name: "Claude")
    public static let codex = AIChoice(id: "codex", name: "Codex"), ollama = AIChoice(id: "ollama", name: "Ollama")
}

public struct AIModel: Hashable, Identifiable, Sendable {
    public let id: String, name: String
    /// Ollama can pass some models on to its own servers.
    public var remote = false
}

/// A service that speaks the common "chat completions" format. Its key is in the keychain, never in here.
public struct AIService: Codable, Hashable, Identifiable {
    public var id = UUID().uuidString
    public var name: String
    public var url: String
    public init(name: String, url: String) { self.name = name; self.url = url }
    public var choice: AIChoice { AIChoice(id: id, name: name) }
    public var isLocal: Bool { Self.local(url) }

    static func local(_ url: String) -> Bool {
        guard let h = URL(string: url)?.host?.lowercased() else { return false }
        return h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "[::1]"
    }

    /// Why this address can't be used, or nil. A key and the chat must not cross a network unencrypted.
    public static func problem(_ url: String) -> String? {
        guard let u = URL(string: url), let s = u.scheme?.lowercased(), u.host != nil, ["http", "https"].contains(s), u.user == nil else { return "That doesn't look like a web address." }
        return s == "https" || local(url) ? nil : "Use an address that starts with https, unless it's on this Mac."
    }
}

/// Keys for services, kept in the macOS keychain.
public enum Keys {
    private static func query(_ id: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "Roundtable", kSecAttrAccount: id]
    }
    private static let test = ProcessInfo.processInfo.environment["ROUNDTABLE_TEST_KEY"], lock = NSLock()
    private nonisolated(unsafe) static var fake: [String: String] = [:]
    public static func get(_ id: String) -> String? {
        // Tests never touch the real keychain.
        if let t = test { return id.hasPrefix("connector:") ? lock.withLock { fake[id] } : t }
        var out: CFTypeRef?
        guard SecItemCopyMatching(query(id).merging([kSecReturnData: true]) { $1 } as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    public static func set(_ key: String, _ id: String) -> Bool {
        if test != nil, id.hasPrefix("connector:") { lock.withLock { fake[id] = key }; return true }
        remove(id)
        return SecItemAdd(query(id).merging([kSecValueData: Data(key.utf8), kSecAttrLabel: "Roundtable service key"]) { $1 } as CFDictionary, nil) == errSecSuccess
    }
    public static func remove(_ id: String) {
        if test != nil, id.hasPrefix("connector:") { lock.withLock { fake[id] = nil }; return }
        SecItemDelete(query(id) as CFDictionary)
    }
}

/// Something other than Claude Code that can speak for an agent. Each message starts from the whole chat, so nothing is kept on the other side.
public enum OtherAI {
    case codex(CodexCLI), chat(ChatEndpoint)

    public func models() async throws -> [AIModel] {
        switch self {
        case .codex(let c): return try await c.models()
        case .chat(let e): return try await e.models()
        }
    }

    /// How much of the chat fits, in characters.
    var room: Int {
        switch self {
        case .codex: return 400_000
        case .chat(let e): return e.room
        }
    }

    func run(model: String, system: String, prompt: String, files: [Attachment], tools: TeamTools,
             onEvent: @escaping @MainActor (TurnEvent) -> Void) async throws -> String {
        switch self {
        case .codex(let c): return try await CodexTurn(c).run(model: model, system: system, prompt: prompt, files: files, tools: tools, onEvent: onEvent)
        case .chat(let e): return try await e.run(model: model, system: system, prompt: prompt, files: files, tools: tools, onEvent: onEvent)
        }
    }
}
