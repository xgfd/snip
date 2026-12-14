import Foundation

/// Reads local agent brain directories (`~/.gemini/antigravity/brain/<id>` and any
/// registered extra subpaths) to extract created/bookmarked artifacts (`.url.json`,
/// `.metadata.json`, `.md`) and concise recent user prompt + assistant reply snippets
/// from `transcript.jsonl`.
public enum BrainContextParser {

    public struct Configuration: Sendable, Equatable {
        public var extraBrainSubpaths: [String]
        public var extraStrippedPathRoots: [String]

        public init(
            extraBrainSubpaths: [String] = [],
            extraStrippedPathRoots: [String] = []
        ) {
            self.extraBrainSubpaths = extraBrainSubpaths
            self.extraStrippedPathRoots = extraStrippedPathRoots
        }
    }

    private final class ConfigStore: @unchecked Sendable {
        static let shared = ConfigStore()

        private let lock = NSLock()
        private var config = Configuration()
        private var pathRegex: NSRegularExpression = BrainContextParser.makeLocalFilePathRegex(extraRoots: [])

        func update(_ next: Configuration) {
            let compiled = BrainContextParser.makeLocalFilePathRegex(extraRoots: next.extraStrippedPathRoots)
            lock.lock()
            config = next
            pathRegex = compiled
            lock.unlock()
        }

        func snapshot() -> (config: Configuration, pathRegex: NSRegularExpression) {
            lock.lock()
            defer { lock.unlock() }
            return (config, pathRegex)
        }
    }

    private static let baseStrippedPathRoots = ["usr", "Users", "tmp", "var", "home"]

    private static let userRequestRegex = try! NSRegularExpression(
        pattern: #"<USER_REQUEST>(.*?)</USER_REQUEST>"#,
        options: [.dotMatchesLineSeparators]
    )
    private static let snipTagRegex = try! NSRegularExpression(
        pattern: #"<snip-[^>]+>.*?</snip-[^>]+>"#,
        options: [.dotMatchesLineSeparators]
    )
    private static let markdownLinkRegex = try! NSRegularExpression(
        pattern: #"\[([^\]]+)\]\(([^)]+)\)"#
    )

    private static func makeLocalFilePathRegex(extraRoots: [String]) -> NSRegularExpression {
        var seen = Set<String>()
        var roots: [String] = []
        for root in baseStrippedPathRoots + extraRoots {
            let trimmed = root.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            roots.append(NSRegularExpression.escapedPattern(for: trimmed))
        }
        let alternation = roots.joined(separator: "|")
        return try! NSRegularExpression(pattern: "(?:file://)?/(?:\(alternation))/\\S+")
    }

    public static func configure(_ configuration: Configuration) {
        ConfigStore.shared.update(configuration)
    }

    public static var defaultRoots: [URL] {
        defaultRoots(configuration: nil)
    }

    public static func defaultRoots(configuration: Configuration? = nil) -> [URL] {
        let cfg = configuration ?? ConfigStore.shared.snapshot().config
        let home = FileManager.default.homeDirectoryForCurrentUser
        var roots = [
            home.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true),
        ]
        for subpath in cfg.extraBrainSubpaths {
            let trimmed = subpath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            roots.append(home.appendingPathComponent(trimmed, isDirectory: true))
        }
        return roots
    }

    /// Loads `SessionContext` for each requested session ID found under `roots`.
    public static func loadContexts(
        sessionIds: [String],
        roots: [URL]? = nil,
        configuration: Configuration? = nil
    ) -> [String: SessionContext] {
        let resolvedRoots = roots ?? defaultRoots(configuration: configuration)
        let pathRegex = configuration.map { makeLocalFilePathRegex(extraRoots: $0.extraStrippedPathRoots) }
            ?? ConfigStore.shared.snapshot().pathRegex
        let fm = FileManager.default
        var result: [String: SessionContext] = [:]

        for cid in sessionIds {
            guard let dir = resolvedRoots.map({ $0.appendingPathComponent(cid, isDirectory: true) })
                .first(where: { fm.fileExists(atPath: $0.path) }),
                  let entries = try? fm.contentsOfDirectory(atPath: dir.path) else {
                continue
            }

            var metaByTarget: [String: [String: Any]] = [:]
            for name in entries where name.hasSuffix(".metadata.json") {
                let target = String(name.dropLast(".metadata.json".count))
                let url = dir.appendingPathComponent(name)
                if let data = try? Data(contentsOf: url),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    metaByTarget[target] = obj
                }
            }

            var artifacts: [SessionArtifact] = []
            var summaries: [String] = []
            for name in entries.sorted() {
                let fileURL = dir.appendingPathComponent(name)
                if name.hasSuffix(".url.json") {
                    guard let data = try? Data(contentsOf: fileURL),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        continue
                    }
                    let meta = metaByTarget[name] ?? [:]
                    let title = String((obj["title"] as? String ?? "").prefix(180))
                    let urlStr = String((obj["url"] as? String ?? "").prefix(240))
                    let userFacing = (meta["userFacing"] as? Bool) ?? false
                    let updatedAt = (meta["updatedAt"] as? String) ?? ""
                    if !title.isEmpty || !urlStr.isEmpty {
                        artifacts.append(SessionArtifact(
                            title: title,
                            url: urlStr,
                            userFacing: userFacing,
                            updatedAt: updatedAt
                        ))
                    }
                    let desc = (meta["summary"] as? String) ?? (obj["description"] as? String) ?? ""
                    if !desc.isEmpty {
                        summaries.append(String(desc.prefix(260)))
                    }
                } else if name.hasSuffix(".md") {
                    let meta = metaByTarget[name] ?? [:]
                    let stem = String(name.dropLast(3))
                        .replacingOccurrences(of: "_", with: " ")
                        .replacingOccurrences(of: "-", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !stem.isEmpty {
                        artifacts.append(SessionArtifact(
                            title: String(stem.prefix(140)),
                            url: "",
                            userFacing: (meta["userFacing"] as? Bool) ?? true,
                            updatedAt: (meta["updatedAt"] as? String) ?? ""
                        ))
                    }
                    if let s = meta["summary"] as? String, !s.isEmpty {
                        summaries.append(String(s.prefix(260)))
                    }
                }
            }

            let (prompts, replies) = extractTranscriptMessages(brainDir: dir, pathRegex: pathRegex)
            if !artifacts.isEmpty || !summaries.isEmpty || !prompts.isEmpty || !replies.isEmpty {
                result[cid] = SessionContext(
                    artifacts: Array(artifacts.prefix(12)),
                    summaries: Array(summaries.prefix(6)),
                    prompts: prompts,
                    replies: replies
                )
            }
        }
        return result
    }

    public static func extractTranscriptMessages(
        brainDir: URL,
        configuration: Configuration? = nil
    ) -> (prompts: [String], replies: [String]) {
        let pathRegex = configuration.map { makeLocalFilePathRegex(extraRoots: $0.extraStrippedPathRoots) }
            ?? ConfigStore.shared.snapshot().pathRegex
        return extractTranscriptMessages(brainDir: brainDir, pathRegex: pathRegex)
    }

    private static func extractTranscriptMessages(
        brainDir: URL,
        pathRegex: NSRegularExpression
    ) -> (prompts: [String], replies: [String]) {
        let tlog = brainDir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
        guard let fh = try? FileHandle(forReadingFrom: tlog) else { return ([], []) }
        defer { try? fh.close() }
        let fileSize = (try? fh.seekToEnd()) ?? 0
        guard fileSize > 0 else { return ([], []) }

        var chunks: [String] = []
        try? fh.seek(toOffset: 0)
        let headLen = Int(min(fileSize, 16_384))
        if let headData = try? fh.read(upToCount: headLen), !headData.isEmpty {
            chunks.append(String(decoding: headData, as: UTF8.self))
        }
        if fileSize > 16_384 {
            let tailStart = max(UInt64(16_384), fileSize > 65_536 ? fileSize - 65_536 : 0)
            try? fh.seek(toOffset: tailStart)
            if let tailData = try? fh.readToEnd(), !tailData.isEmpty {
                var s = String(decoding: tailData, as: UTF8.self)
                if let nl = s.firstIndex(of: "\n") {
                    s = String(s[s.index(after: nl)...])
                }
                chunks.append(s)
            }
        }

        var seenPrompts = Set<String>()
        var prompts: [String] = []
        var seenReplies = Set<String>()
        var replies: [String] = []

        for chunk in chunks {
            for line in chunk.split(separator: "\n") {
                let isUser = line.contains("\"USER_INPUT\"")
                let isReply = line.contains("\"PLANNER_RESPONSE\"") && line.contains("\"content\"")
                guard isUser || isReply else { continue }
                guard let data = String(line).data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let content = obj["content"] as? String else {
                    continue
                }
                let kind = obj["type"] as? String
                if kind == "USER_INPUT" {
                    let cleaned = cleanUserPrompt(content)
                    if !cleaned.isEmpty && seenPrompts.insert(cleaned).inserted {
                        prompts.append(cleaned)
                    }
                } else if kind == "PLANNER_RESPONSE" {
                    let cleaned = cleanAssistantReply(content, pathRegex: pathRegex)
                    if cleaned.count >= 12 && seenReplies.insert(cleaned).inserted {
                        replies.append(cleaned)
                    }
                }
            }
        }
        let trimmedPrompts = prompts.count <= 4 ? prompts : (Array(prompts.prefix(1)) + Array(prompts.suffix(3)))
        let trimmedReplies = Array(replies.suffix(3))
        return (trimmedPrompts, trimmedReplies)
    }

    public static func cleanUserPrompt(_ raw: String) -> String {
        var content = raw
        if let m = userRequestRegex.firstMatch(in: content, range: NSRange(location: 0, length: (content as NSString).length)),
           m.range(at: 1).location != NSNotFound {
            content = (content as NSString).substring(with: m.range(at: 1))
        }
        content = snipTagRegex.stringByReplacingMatches(
            in: content,
            range: NSRange(location: 0, length: (content as NSString).length),
            withTemplate: " "
        )
        return collapseWhitespace(content, limit: 200)
    }

    public static func cleanAssistantReply(_ raw: String, configuration: Configuration? = nil) -> String {
        let pathRegex = configuration.map { makeLocalFilePathRegex(extraRoots: $0.extraStrippedPathRoots) }
            ?? ConfigStore.shared.snapshot().pathRegex
        return cleanAssistantReply(raw, pathRegex: pathRegex)
    }

    private static func cleanAssistantReply(_ raw: String, pathRegex: NSRegularExpression) -> String {
        var content = markdownLinkRegex.stringByReplacingMatches(
            in: raw,
            range: NSRange(location: 0, length: (raw as NSString).length),
            withTemplate: "$1 $2"
        )
        content = pathRegex.stringByReplacingMatches(
            in: content,
            range: NSRange(location: 0, length: (content as NSString).length),
            withTemplate: " "
        )
        return collapseWhitespace(content, limit: 260)
    }

    private static func collapseWhitespace(_ s: String, limit: Int) -> String {
        let collapsed = s
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(collapsed.prefix(limit))
    }
}
