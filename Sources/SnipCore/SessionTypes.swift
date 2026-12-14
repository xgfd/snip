import Foundation

public struct CascadeBackend: Hashable, Identifiable, Sendable {
    public let rawValue: String
    public let displayName: String

    public init(rawValue: String, displayName: String) {
        self.rawValue = rawValue
        self.displayName = displayName
    }

    public var id: String { rawValue }

    public static func == (lhs: CascadeBackend, rhs: CascadeBackend) -> Bool {
        lhs.rawValue == rhs.rawValue
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(rawValue)
    }

    public static let antigravity = CascadeBackend(
        rawValue: "antigravity",
        displayName: "Antigravity"
    )

    public static let claude = CascadeBackend(
        rawValue: "claude",
        displayName: "Claude App"
    )

    public static let chatgpt = CascadeBackend(
        rawValue: "chatgpt",
        displayName: "ChatGPT App"
    )

    public static let codex = CascadeBackend(
        rawValue: "codex",
        displayName: "Codex App"
    )

    public static let claudeCLI = CascadeBackend(
        rawValue: "claude-cli",
        displayName: "Claude Code CLI"
    )

    public static let codexCLI = CascadeBackend(
        rawValue: "codex-cli",
        displayName: "Codex CLI"
    )
}

public struct CascadeSession: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let summary: String
    public let lastModified: String
    public let lastUserViewTime: String
    public let pinned: Bool
    public let running: Bool
    public let workingDirectory: String

    public init(
        id: String,
        title: String,
        summary: String = "",
        lastModified: String = "",
        lastUserViewTime: String = "",
        pinned: Bool = false,
        running: Bool = false,
        workingDirectory: String = ""
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.lastModified = lastModified
        self.lastUserViewTime = lastUserViewTime
        self.pinned = pinned
        self.running = running
        self.workingDirectory = workingDirectory
    }
}

public struct SessionArtifact: Codable, Hashable, Sendable {
    public let title: String
    public let url: String
    public let userFacing: Bool
    public let updatedAt: String

    public init(title: String, url: String, userFacing: Bool, updatedAt: String = "") {
        self.title = title
        self.url = url
        self.userFacing = userFacing
        self.updatedAt = updatedAt
    }
}

public struct SessionContext: Codable, Hashable, Sendable {
    public let artifacts: [SessionArtifact]
    public let summaries: [String]
    public let prompts: [String]
    public let replies: [String]

    public init(
        artifacts: [SessionArtifact] = [],
        summaries: [String] = [],
        prompts: [String] = [],
        replies: [String] = []
    ) {
        self.artifacts = artifacts
        self.summaries = summaries
        self.prompts = prompts
        self.replies = replies
    }
}

public enum CascadeSendTarget: Hashable, Sendable {
    case currentChat
    case newChat
    case session(CascadeSession)
}

public enum CascadeSendItem: Sendable {
    case capture(SelectionContext)
    case image(Data, name: String)
    case text(filename: String, content: String)
}
