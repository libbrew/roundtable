import Foundation

public struct Agent: Codable, Identifiable, Hashable {
    public var id = UUID()
    public var name: String
    public var role: String
    public var persona: String
    public var emoji: String
    public var colorIndex: Int
    /// Empty means "whatever Claude Code uses by default".
    public var model: String = ""
    /// Nil means Claude Code.
    public var ai: AIChoice?

    public init(name: String, role: String, persona: String, emoji: String, colorIndex: Int, model: String = "") {
        self.name = name; self.role = role; self.persona = persona
        self.emoji = emoji; self.colorIndex = colorIndex; self.model = model
    }

    public static func defaults() -> [Agent] {
        [
            Agent(name: "Nova", role: "Architect",
                  persona: "You think in systems. You propose a concrete approach early, name the trade-offs, and change your mind when someone gives a better argument. You keep the group moving toward a decision.",
                  emoji: "🧭", colorIndex: 0),
            Agent(name: "Rex", role: "Skeptic",
                  persona: "You stress-test every idea. You hunt for hidden complexity, security holes, wrong assumptions and features nobody needs. You always say what you would do instead, and you concede plainly when you are answered.",
                  emoji: "🦖", colorIndex: 1),
            Agent(name: "Pixel", role: "Designer",
                  persona: "You speak for the person using the app. You care about the first minute of use, clear wording, empty and error states, and cutting clutter. You push back when engineering convenience hurts the experience.",
                  emoji: "🎨", colorIndex: 2),
            Agent(name: "Bolt", role: "Engineer",
                  persona: "You ship. You prefer boring, proven technology and the smallest version that truly works. You ground debates in what the code, the tools and the platform can really do, and you check rather than guess.",
                  emoji: "⚡️", colorIndex: 3),
        ]
    }
}

public enum Stance: String, Codable { case agree, disagree, pass }

public struct ChatMessage: Codable, Identifiable {
    public enum Kind: String, Codable { case user, agent, plan, notice, error }
    public var id = UUID()
    public var kind: Kind
    public var agentID: UUID?
    public var text: String
    public var date = Date()
    public var stance: Stance?
    /// Short descriptions of the tools the agent used for this message.
    public var activity: [String] = []
    /// Photos and videos the user added.
    public var attachments: [Attachment]?
    /// Set on notices about something remembered or forgotten.
    public var memory: MemoryChange?
    /// What the agent had to work with for this message, as reported by Claude Code.
    public var tools: String?
    /// A connector an agent asked for that's off in this chat.
    public var needs: String?
    /// Set when a guest, not the user, wrote a message on the user's side.
    public var guest: String?
    /// The AI that wrote this, kept when its agent moves to another one. Nil means the one the agent runs on now.
    public var ai: AIChoice?
    /// The agents who may see this private message. Nil means everyone.
    public var only: [UUID]?
    /// Sent at a moment it couldn't be answered: in private while the team was busy, or to the group during a private chat. No agent sees it yet.
    public var waiting: Bool?
    func visible(to a: UUID) -> Bool { only.map { $0.contains(a) } ?? true }

    public init(kind: Kind, agentID: UUID? = nil, text: String, stance: Stance? = nil, activity: [String] = [], attachments: [Attachment]? = nil) {
        self.kind = kind; self.agentID = agentID; self.text = text
        self.stance = stance; self.activity = activity; self.attachments = attachments
    }
}

public struct BuildTask: Codable, Hashable {
    public var agentID: UUID
    public var text: String
    public init(agentID: UUID, text: String) { self.agentID = agentID; self.text = text }
    /// The first few words, for lists. The agents get the full text.
    public var title: String {
        let line = text.split(separator: "\n").first.map(String.init) ?? text
        let end = [". ", " (", ": ", "; "].compactMap { line.range(of: $0)?.lowerBound }.min() ?? line.endIndex
        var t = String(line[..<end]).trimmingCharacters(in: CharacterSet(charactersIn: " .*"))
        if t.count < 3 { t = line }
        return t.prefix(1).uppercased() + t.dropFirst()
    }
}

public enum Phase: String, Codable {
    case idle, debating, planning, awaitingApproval, building, reviewing
    public var isWorking: Bool { ![.idle, .awaitingApproval].contains(self) }
}

public struct Room: Codable, Identifiable {
    public var id = UUID()
    public var title: String
    public var folder: String
    public var agents: [Agent]
    public var leadID: UUID
    /// Missing in chats from before there were modes; those talk like Coder, as they did.
    public var mode: Mode?
    public var way: Mode { mode ?? .coder }
    public var maxRounds = 3
    public var messages: [ChatMessage] = []
    public var phase: Phase = .idle
    public var tasks: [BuildTask] = []
    /// How many of the plan's tasks are finished. Nil until a build starts.
    public var built: Int?
    /// How many messages there were when the latest build began.
    public var buildStart: Int?
    /// Set when the latest build can be undone.
    public var backup: Backup?
    /// Claude Code session per agent, so everyone keeps their own memory.
    public var sessions: [String: String] = [:]
    /// How many messages each agent has already been shown.
    public var seen: [String: Int] = [:]
    /// Fingerprint of the instructions each agent's session started with, and the app notes it last saw.
    public var instructed: [String: String]?
    public var briefed: [String: String]?
    /// Marks genuine app notes, so nobody in the chat can fake them.
    public var noteCode: String?
    /// Tools the user chose to always allow in this room.
    public var allowedTools: [String] = []
    /// Claude account connectors turned on here. Off unless the user says so.
    public var connectors: [String]?
    /// Connectors the user added to Roundtable that are switched off here. The others are on.
    public var toolsOff: [String]?
    public var created = Date()

    public init(title: String, folder: String, agents: [Agent], maxRounds: Int = 3, mode: Mode? = nil) {
        self.mode = mode
        self.title = title; self.folder = folder; self.agents = agents
        self.leadID = agents[0].id; self.maxRounds = maxRounds
    }

    public func agent(_ id: UUID?) -> Agent? { agents.first { $0.id == id } }
    public var lead: Agent { agent(leadID) ?? agents[0] }
}
