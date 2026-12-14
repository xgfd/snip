import Foundation

public enum CLIAgentKind: String, Sendable, CaseIterable {
    case claudeCode
    case codex

    public var executableName: String {
        switch self {
        case .claudeCode: return "claude"
        case .codex: return "codex"
        }
    }
}

public struct CLISessionEntry: Equatable, Sendable {
    public let session: CascadeSession
    public let context: SessionContext

    public init(session: CascadeSession, context: SessionContext) {
        self.session = session
        self.context = context
    }
}

public struct CLIAttachment: Equatable, Sendable {
    public let index: Int
    public let imagePath: URL?
    public let textPath: URL?
    public let displayName: String
    public let captureMarkdown: String?

    public init(
        index: Int,
        imagePath: URL? = nil,
        textPath: URL? = nil,
        displayName: String,
        captureMarkdown: String? = nil
    ) {
        self.index = index
        self.imagePath = imagePath
        self.textPath = textPath
        self.displayName = displayName
        self.captureMarkdown = captureMarkdown
    }
}

/// Pure, testable session discovery, transcript context extraction, and shell
/// launch-command construction for Claude Code (`claude`) and OpenAI Codex CLI (`codex`).
public enum CLISessionParser {

    private static let headReadBytes = 65_536
    private static let tailReadBytes = 65_536

    // MARK: - Executable Resolution

    /// Resolves a CLI binary on macOS even when launched from a GUI `.app`
    /// bundle whose inherited `PATH` lacks Homebrew, `~/.local/bin`, or nvm.
    public static func resolveExecutable(
        named name: String,
        extraCandidates: [String] = [],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let fm = FileManager.default
        let home = homeDirectory.path
        var candidates: [String] = []

        if let envPath = environment["PATH"], !envPath.isEmpty {
            for dir in envPath.split(separator: ":") where !dir.isEmpty {
                candidates.append("\(dir)/\(name)")
            }
        }

        candidates.append(contentsOf: [
            "\(home)/.local/bin/\(name)",
            "\(home)/.claude/local/\(name)",
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "\(home)/.npm-global/bin/\(name)",
            "\(home)/.volta/bin/\(name)",
            "\(home)/.bun/bin/\(name)",
            "\(home)/.cargo/bin/\(name)",
            "\(home)/.asdf/shims/\(name)",
            "\(home)/.mise/shims/\(name)",
            "\(home)/.local/share/mise/shims/\(name)",
        ])

        // Probe nvm-managed Node bins newest version first.
        let nvmRoot = homeDirectory.appendingPathComponent(".nvm/versions/node", isDirectory: true)
        if let versions = try? fm.contentsOfDirectory(atPath: nvmRoot.path) {
            let sorted = versions.sorted { lhs, rhs in
                lhs.compare(rhs, options: .numeric) == .orderedDescending
            }
            for version in sorted {
                candidates.append(nvmRoot.appendingPathComponent("\(version)/bin/\(name)").path)
            }
        }

        candidates.append(contentsOf: extraCandidates)

        var seen = Set<String>()
        for path in candidates {
            guard seen.insert(path).inserted else { continue }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir),
               !isDir.boolValue,
               fm.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    // MARK: - Claude Code Sessions (~/.claude/projects)

    private struct ClaudeIndexEntry {
        let sessionId: String
        let summary: String
        let customTitle: String
        let firstPrompt: String
        let projectPath: String
        let modified: String
        let isSidechain: Bool
    }

    /// Reads recent Claude Code sessions from `~/.claude/projects/`, combining
    /// `sessions-index.json` (when present) with live `.jsonl` transcripts so
    /// newly created or unindexed sessions always appear.
    public static func loadClaudeSessions(
        claudeDir: URL? = nil,
        limit: Int = 40
    ) -> [CLISessionEntry] {
        let fm = FileManager.default
        let root = claudeDir ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true)
        let projectsDir = root.appendingPathComponent("projects", isDirectory: true)
        guard let projectDirs = try? fm.contentsOfDirectory(
            at: projectsDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var indexById: [String: ClaudeIndexEntry] = [:]
        var jsonlFiles: [(url: URL, mtime: Date, projectDirName: String)] = []

        for dir in projectDirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }

            let indexURL = dir.appendingPathComponent("sessions-index.json")
            for entry in parseClaudeSessionsIndex(at: indexURL) {
                if let existing = indexById[entry.sessionId], existing.modified > entry.modified {
                    continue
                }
                indexById[entry.sessionId] = entry
            }

            guard let contents = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for fileURL in contents {
                guard fileURL.pathExtension == "jsonl" else { continue }
                let stem = fileURL.deletingPathExtension().lastPathComponent
                if stem.isEmpty || stem.hasPrefix("agent-") { continue }
                guard (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                    continue
                }
                let mtime = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    ?? .distantPast
                jsonlFiles.append((fileURL, mtime, dir.lastPathComponent))
            }
        }

        let candidateCap = max(limit * 2, 60)
        jsonlFiles.sort { $0.mtime > $1.mtime }

        var byId: [String: CLISessionEntry] = [:]
        for item in jsonlFiles.prefix(candidateCap) {
            let fallbackId = item.url.deletingPathExtension().lastPathComponent
            let indexed = indexById[fallbackId]
            if indexed?.isSidechain == true { continue }

            let parsed = parseClaudeTranscript(at: item.url, fallbackSessionId: fallbackId, fallbackMtime: item.mtime)
            if parsed.isSidechainOnly { continue }

            let sessionId = parsed.sessionId.isEmpty ? fallbackId : parsed.sessionId
            let cwd = !parsed.cwd.isEmpty ? parsed.cwd : (indexed?.projectPath ?? "")
            let customTitle = !parsed.customTitle.isEmpty ? parsed.customTitle : (indexed?.customTitle ?? "")
            let summary = !parsed.summary.isEmpty ? parsed.summary : (indexed?.summary ?? "")
            let firstPrompt = parsed.prompts.first ?? cleanClaudePrompt(indexed?.firstPrompt ?? "")

            let title = pickSessionTitle(
                preferred: customTitle,
                summary: summary,
                firstPrompt: firstPrompt
            )
            guard !title.isEmpty else { continue }

            let lastModified = maxTimestamp(parsed.lastTimestamp, indexed?.modified ?? "")
            let summaries = buildContextSummaries(summary: summary, workingDirectory: cwd)
            let prompts = compactPrompts(parsed.prompts, fallbackFirst: firstPrompt)
            let replies = Array(parsed.replies.suffix(3))

            let entry = CLISessionEntry(
                session: CascadeSession(
                    id: sessionId,
                    title: title,
                    summary: summary,
                    lastModified: lastModified,
                    workingDirectory: cwd
                ),
                context: SessionContext(
                    artifacts: [],
                    summaries: summaries,
                    prompts: prompts,
                    replies: replies
                )
            )
            if let existing = byId[sessionId], existing.session.lastModified > entry.session.lastModified {
                continue
            }
            byId[sessionId] = entry
        }

        // Include indexed sessions that may not have been among the top scanned files.
        for (sid, idx) in indexById where byId[sid] == nil && !idx.isSidechain {
            let cleanedFirst = cleanClaudePrompt(idx.firstPrompt)
            let title = pickSessionTitle(
                preferred: idx.customTitle,
                summary: idx.summary,
                firstPrompt: cleanedFirst
            )
            guard !title.isEmpty else { continue }
            let summaries = buildContextSummaries(summary: idx.summary, workingDirectory: idx.projectPath)
            let prompts = cleanedFirst.isEmpty ? [] : [cleanedFirst]
            byId[sid] = CLISessionEntry(
                session: CascadeSession(
                    id: sid,
                    title: title,
                    summary: idx.summary,
                    lastModified: idx.modified,
                    workingDirectory: idx.projectPath
                ),
                context: SessionContext(
                    artifacts: [],
                    summaries: summaries,
                    prompts: prompts,
                    replies: []
                )
            )
        }

        return Array(
            byId.values
                .sorted { $0.session.lastModified > $1.session.lastModified }
                .prefix(limit)
        )
    }

    private static func parseClaudeSessionsIndex(at url: URL) -> [ClaudeIndexEntry] {
        guard let data = try? Data(contentsOf: url),
              let raw = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }
        let items: [[String: Any]]
        if let dict = raw as? [String: Any], let entries = dict["entries"] as? [[String: Any]] {
            items = entries
        } else if let array = raw as? [[String: Any]] {
            items = array
        } else {
            return []
        }
        return items.compactMap { item in
            guard let sid = item["sessionId"] as? String, !sid.isEmpty else { return nil }
            return ClaudeIndexEntry(
                sessionId: sid,
                summary: (item["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                customTitle: ((item["customTitle"] as? String) ?? (item["custom-title"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                firstPrompt: (item["firstPrompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                projectPath: (item["projectPath"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                modified: (item["modified"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                isSidechain: (item["isSidechain"] as? Bool) ?? false
            )
        }
    }

    private struct ParsedClaudeTranscript {
        var sessionId: String = ""
        var cwd: String = ""
        var customTitle: String = ""
        var summary: String = ""
        var lastTimestamp: String = ""
        var prompts: [String] = []
        var replies: [String] = []
        var isSidechainOnly: Bool = false
    }

    private static func parseClaudeTranscript(
        at url: URL,
        fallbackSessionId: String,
        fallbackMtime: Date
    ) -> ParsedClaudeTranscript {
        var result = ParsedClaudeTranscript(
            sessionId: fallbackSessionId
        )
        let lines = readHeadAndTailLines(at: url)
        var seenPrompts = Set<String>()
        var seenReplies = Set<String>()
        var sawMainLine = false
        var sawSidechainLine = false

        for line in lines {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            if (obj["isSidechain"] as? Bool) == true {
                sawSidechainLine = true
                continue
            }
            sawMainLine = true

            if let sid = obj["sessionId"] as? String, !sid.isEmpty {
                result.sessionId = sid
            }
            if result.cwd.isEmpty, let cwd = obj["cwd"] as? String, !cwd.isEmpty {
                result.cwd = cwd
            }
            if let ts = obj["timestamp"] as? String, ts > result.lastTimestamp {
                result.lastTimestamp = ts
            }

            let kind = obj["type"] as? String ?? ""
            if kind == "custom-title" || kind == "customTitle" {
                let rawTitle = (obj["customTitle"] as? String) ?? (obj["custom-title"] as? String) ?? ""
                let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.customTitle = trimmed }
                continue
            }
            if let directCustom = (obj["customTitle"] as? String) ?? (obj["custom-title"] as? String) {
                let trimmed = directCustom.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.customTitle = trimmed }
            }
            if kind == "summary", let sum = obj["summary"] as? String {
                let trimmed = sum.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.summary = trimmed }
                continue
            }

            if (obj["isMeta"] as? Bool) == true { continue }

            guard let message = obj["message"] as? [String: Any] else { continue }
            let role = (message["role"] as? String) ?? kind
            let extracted = extractMessageText(from: message["content"])
            guard !extracted.isEmpty else { continue }

            if role == "user" {
                let cleaned = cleanClaudePrompt(extracted)
                if !cleaned.isEmpty && seenPrompts.insert(cleaned).inserted {
                    result.prompts.append(cleaned)
                }
            } else if role == "assistant" {
                let cleaned = BrainContextParser.cleanAssistantReply(extracted)
                if cleaned.count >= 12 && seenReplies.insert(cleaned).inserted {
                    result.replies.append(cleaned)
                }
            }
        }

        if !sawMainLine && sawSidechainLine {
            result.isSidechainOnly = true
        }
        if result.lastTimestamp.isEmpty {
            result.lastTimestamp = isoTimestamp(from: fallbackMtime)
        }
        return result
    }

    // MARK: - Codex CLI Sessions (~/.codex/sessions)

    private struct CodexIndexEntry {
        let id: String
        let threadName: String
        let updatedAt: String
        let cwd: String
        let archived: Bool
    }

    /// Reads recent OpenAI Codex CLI sessions from `$CODEX_HOME/sessions/`
    /// (default `~/.codex/sessions/`), overlaying titles from `session_index.jsonl`.
    public static func loadCodexSessions(
        codexDir: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        limit: Int = 40
    ) -> [CLISessionEntry] {
        let fm = FileManager.default
        let root: URL
        if let codexDir {
            root = codexDir
        } else if let envHome = environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !envHome.isEmpty {
            let expanded = (envHome as NSString).expandingTildeInPath
            root = URL(fileURLWithPath: expanded, isDirectory: true)
        } else {
            root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        }

        let indexById = parseCodexSessionIndex(at: root.appendingPathComponent("session_index.jsonl"))
        let sessionsRoot = root.appendingPathComponent("sessions", isDirectory: true)
        let rolloutFiles = collectCodexRolloutFiles(under: sessionsRoot, maxCount: max(limit * 2, 60))

        var byId: [String: CLISessionEntry] = [:]
        for item in rolloutFiles {
            let parsed = parseCodexRollout(at: item.url, fallbackMtime: item.mtime)
            guard !parsed.isSubagent, !parsed.sessionId.isEmpty else { continue }
            let indexed = indexById[parsed.sessionId]
            if indexed?.archived == true { continue }

            let threadName = indexed?.threadName ?? ""
            let cwd = !parsed.cwd.isEmpty ? parsed.cwd : (indexed?.cwd ?? "")
            let firstPrompt = parsed.prompts.first ?? ""
            let title = pickSessionTitle(
                preferred: threadName,
                summary: "",
                firstPrompt: firstPrompt
            )
            guard !title.isEmpty else { continue }

            let lastModified = maxTimestamp(parsed.lastTimestamp, indexed?.updatedAt ?? "")
            let summaries = buildContextSummaries(summary: threadName, workingDirectory: cwd)
            let prompts = compactPrompts(parsed.prompts, fallbackFirst: firstPrompt)
            let replies = Array(parsed.replies.suffix(3))

            let entry = CLISessionEntry(
                session: CascadeSession(
                    id: parsed.sessionId,
                    title: title,
                    summary: threadName,
                    lastModified: lastModified,
                    workingDirectory: cwd
                ),
                context: SessionContext(
                    artifacts: [],
                    summaries: summaries,
                    prompts: prompts,
                    replies: replies
                )
            )
            if let existing = byId[parsed.sessionId], existing.session.lastModified > entry.session.lastModified {
                continue
            }
            byId[parsed.sessionId] = entry
        }

        return Array(
            byId.values
                .sorted { $0.session.lastModified > $1.session.lastModified }
                .prefix(limit)
        )
    }

    private static func parseCodexSessionIndex(at url: URL) -> [String: CodexIndexEntry] {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return [:]
        }
        var result: [String: CodexIndexEntry] = [:]
        for line in text.split(separator: "\n") {
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let id = obj["id"] as? String, !id.isEmpty else {
                continue
            }
            let threadName = ((obj["thread_name"] as? String)
                ?? (obj["title"] as? String)
                ?? (obj["name"] as? String)
                ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let updatedAt = (obj["updated_at"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let cwd = (obj["cwd"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let archived = (obj["archived"] as? Bool) ?? false
            result[id] = CodexIndexEntry(
                id: id,
                threadName: threadName,
                updatedAt: updatedAt,
                cwd: cwd,
                archived: archived
            )
        }
        return result
    }

    private static func collectCodexRolloutFiles(
        under sessionsRoot: URL,
        maxCount: Int
    ) -> [(url: URL, mtime: Date)] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sessionsRoot.path) else { return [] }

        var files: [(url: URL, mtime: Date)] = []

        func scanDir(_ dir: URL, depth: Int) {
            guard let entries = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return }

            // Sort descending by name so YYYY/MM/DD directories are visited newest-first.
            let sorted = entries.sorted { $0.lastPathComponent > $1.lastPathComponent }
            for entry in sorted {
                let vals = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey])
                if vals?.isDirectory == true {
                    if depth < 3 {
                        scanDir(entry, depth: depth + 1)
                        if files.count >= maxCount * 2 { return }
                    }
                } else if vals?.isRegularFile == true, entry.pathExtension == "jsonl" {
                    let mtime = vals?.contentModificationDate ?? .distantPast
                    files.append((entry, mtime))
                }
            }
        }

        scanDir(sessionsRoot, depth: 0)
        files.sort { $0.mtime > $1.mtime }
        return Array(files.prefix(maxCount))
    }

    private struct ParsedCodexRollout {
        var sessionId: String = ""
        var cwd: String = ""
        var lastTimestamp: String = ""
        var prompts: [String] = []
        var replies: [String] = []
        var isSubagent: Bool = false
    }

    private static func parseCodexRollout(at url: URL, fallbackMtime: Date) -> ParsedCodexRollout {
        var result = ParsedCodexRollout()
        let lines = readHeadAndTailLines(at: url)
        var seenPrompts = Set<String>()
        var seenReplies = Set<String>()

        for line in lines {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            if let ts = obj["timestamp"] as? String, ts > result.lastTimestamp {
                result.lastTimestamp = ts
            }

            let type = obj["type"] as? String ?? ""
            let payload = obj["payload"] as? [String: Any] ?? [:]

            switch type {
            case "session_meta":
                if let id = payload["id"] as? String, !id.isEmpty {
                    result.sessionId = id
                }
                if let cwd = payload["cwd"] as? String, !cwd.isEmpty {
                    result.cwd = cwd
                }
                if let ts = payload["timestamp"] as? String, ts > result.lastTimestamp {
                    result.lastTimestamp = ts
                }
                if let source = payload["source"] as? String,
                   source.lowercased().contains("subagent") {
                    result.isSubagent = true
                } else if let sourceDict = payload["source"] as? [String: Any],
                          sourceDict.keys.contains(where: { $0.lowercased().contains("subagent") }) {
                    result.isSubagent = true
                }

            case "event_msg":
                let eventType = payload["type"] as? String ?? ""
                if eventType == "user_message", let msg = payload["message"] as? String {
                    let cleaned = cleanCodexPrompt(msg)
                    if !cleaned.isEmpty && seenPrompts.insert(cleaned).inserted {
                        result.prompts.append(cleaned)
                    }
                } else if eventType == "agent_message", let msg = payload["message"] as? String {
                    let cleaned = BrainContextParser.cleanAssistantReply(msg)
                    if cleaned.count >= 12 && seenReplies.insert(cleaned).inserted {
                        result.replies.append(cleaned)
                    }
                }

            case "response_item":
                guard (payload["type"] as? String) == "message" else { continue }
                let role = payload["role"] as? String ?? ""
                let text = extractMessageText(from: payload["content"])
                guard !text.isEmpty else { continue }
                if role == "user" {
                    let cleaned = cleanCodexPrompt(text)
                    if !cleaned.isEmpty && seenPrompts.insert(cleaned).inserted {
                        result.prompts.append(cleaned)
                    }
                } else if role == "assistant" {
                    let cleaned = BrainContextParser.cleanAssistantReply(text)
                    if cleaned.count >= 12 && seenReplies.insert(cleaned).inserted {
                        result.replies.append(cleaned)
                    }
                }

            default:
                break
            }
        }

        if result.lastTimestamp.isEmpty {
            result.lastTimestamp = isoTimestamp(from: fallbackMtime)
        }
        return result
    }

    // MARK: - Prompt, Command & Shell Script Construction

    /// Formats the user prompt and attachment references for the target CLI.
    /// Claude Code reads image files via file paths in the prompt; Codex CLI
    /// attaches images natively via `-i` while still receiving capture metadata
    /// and any text file attachments in the prompt.
    public static func buildPrompt(
        kind: CLIAgentKind,
        attachments: [CLIAttachment],
        userPrompt: String
    ) -> String {
        let trimmed = userPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let numbered = attachments.count > 1 || (1...max(attachments.count, 1)).contains { trimmed.contains("#\($0)") }
        var blocks: [String] = []

        for att in attachments {
            let label = numbered ? "#\(att.index)" : nil
            if let imgPath = att.imagePath {
                switch kind {
                case .claudeCode:
                    if let md = att.captureMarkdown, !md.isEmpty {
                        blocks.append("\(md)\nScreenshot file\(label.map { " (\($0))" } ?? ""): \(imgPath.path)")
                    } else if let label {
                        blocks.append("Attached image \(label): \(imgPath.path)")
                    } else {
                        blocks.append("Attached image: \(imgPath.path)")
                    }
                case .codex:
                    if let md = att.captureMarkdown, !md.isEmpty {
                        blocks.append(md)
                    } else if let label {
                        blocks.append("Image \(label) attached (\(att.displayName)).")
                    }
                }
            } else if let txtPath = att.textPath {
                if let label {
                    blocks.append("Attached file \(label) (`\(att.displayName)`): \(txtPath.path)")
                } else {
                    blocks.append("Attached file (`\(att.displayName)`): \(txtPath.path)")
                }
            }
        }

        let defaultQuestion: String
        if attachments.count > 1 {
            defaultQuestion = "Please inspect these \(attachments.count) attachments."
        } else if attachments.first?.imagePath != nil {
            defaultQuestion = "Please inspect this screenshot."
        } else {
            defaultQuestion = "Please inspect this attachment."
        }

        let finalQuestion = trimmed.isEmpty ? defaultQuestion : trimmed
        return (blocks + [finalQuestion]).joined(separator: "\n\n")
    }

    /// Builds the exact argument vector (including the executable at index 0)
    /// to launch or resume an interactive CLI session safely.
    public static func buildCommand(
        kind: CLIAgentKind,
        executablePath: String,
        attachmentsDirectory: URL?,
        imagePaths: [URL],
        sessionId: String?,
        prompt: String
    ) -> [String] {
        var args = [executablePath]
        let trimmedSession = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSession = trimmedSession.map { !$0.isEmpty } ?? false

        switch kind {
        case .claudeCode:
            if let dir = attachmentsDirectory {
                args.append(contentsOf: ["--add-dir", dir.path])
            }
            if hasSession, let sid = trimmedSession {
                args.append(contentsOf: ["--resume", sid])
            }
            args.append("--")
            args.append(prompt)

        case .codex:
            if hasSession {
                args.append("resume")
            }
            for img in imagePaths {
                args.append(contentsOf: ["-i", img.path])
            }
            if let dir = attachmentsDirectory {
                args.append(contentsOf: ["--add-dir", dir.path])
            }
            args.append("--")
            if hasSession, let sid = trimmedSession {
                args.append(sid)
            }
            args.append(prompt)
        }

        return args
    }

    /// Renders a self-contained POSIX-quoted zsh `.command` script that sets
    /// `PATH`, `cd`s to the session's workspace, and `exec`s the CLI.
    public static func buildLaunchScript(
        workingDirectory: String?,
        executablePath: String,
        arguments: [String]
    ) -> String {
        let binDir = URL(fileURLWithPath: executablePath).deletingLastPathComponent().path
        var lines = [
            "#!/bin/zsh",
            "# Generated by Snip",
            "export PATH=\(shellQuote(binDir)):/opt/homebrew/bin:/usr/local/bin:\"$HOME/.local/bin:$PATH\"",
        ]
        if let wd = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !wd.isEmpty {
            lines.append("cd \(shellQuote(wd)) 2>/dev/null || cd \"$HOME\"")
        } else {
            lines.append("cd \"$HOME\"")
        }
        let quotedCmd = arguments.map(shellQuote).joined(separator: " ")
        lines.append("exec \(quotedCmd)")
        return lines.joined(separator: "\n") + "\n"
    }

    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Internal Parsing Helpers

    private static func readHeadAndTailLines(at url: URL) -> [String] {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? fh.close() }
        let fileSize = (try? fh.seekToEnd()) ?? 0
        guard fileSize > 0 else { return [] }

        var chunks: [String] = []
        try? fh.seek(toOffset: 0)
        let headLen = Int(min(fileSize, UInt64(headReadBytes)))
        if let headData = try? fh.read(upToCount: headLen), !headData.isEmpty {
            chunks.append(String(decoding: headData, as: UTF8.self))
        }
        if fileSize > UInt64(headReadBytes) {
            let tailStart = max(
                UInt64(headReadBytes),
                fileSize > UInt64(tailReadBytes) ? fileSize - UInt64(tailReadBytes) : 0
            )
            try? fh.seek(toOffset: tailStart)
            if let tailData = try? fh.readToEnd(), !tailData.isEmpty {
                var s = String(decoding: tailData, as: UTF8.self)
                if let nl = s.firstIndex(of: "\n") {
                    s = String(s[s.index(after: nl)...])
                }
                chunks.append(s)
            }
        }

        var lines: [String] = []
        for chunk in chunks {
            for raw in chunk.split(separator: "\n", omittingEmptySubsequences: true) {
                lines.append(String(raw))
            }
        }
        return lines
    }

    private static func extractMessageText(from content: Any?) -> String {
        if let str = content as? String {
            return str
        }
        if let blocks = content as? [[String: Any]] {
            var parts: [String] = []
            for block in blocks {
                let blockType = (block["type"] as? String) ?? ""
                if blockType.isEmpty || blockType == "text" || blockType == "input_text" || blockType == "output_text" {
                    if let text = block["text"] as? String, !text.isEmpty {
                        parts.append(text)
                    }
                }
            }
            return parts.joined(separator: "\n")
        }
        return ""
    }

    private static let claudeNoisePrefixes = [
        "<command-name>",
        "<local-command-",
        "<system-reminder>",
        "<task-notification>",
        "Caveat: The messages below were generated",
    ]

    private static func cleanClaudePrompt(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        for prefix in claudeNoisePrefixes where trimmed.hasPrefix(prefix) {
            return ""
        }
        return BrainContextParser.cleanUserPrompt(trimmed)
    }

    private static let codexNoisePrefixes = [
        "<environment_context>",
        "<INSTRUCTIONS>",
        "<permissions instructions>",
        "<collaboration_mode>",
        "<user_instructions>",
        "<turn_aborted>",
        "# AGENTS.md instructions",
    ]

    private static func cleanCodexPrompt(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        for prefix in codexNoisePrefixes where trimmed.hasPrefix(prefix) {
            return ""
        }
        return BrainContextParser.cleanUserPrompt(trimmed)
    }

    private static func pickSessionTitle(preferred: String, summary: String, firstPrompt: String) -> String {
        let chosen: String
        if !preferred.isEmpty {
            chosen = preferred
        } else if !summary.isEmpty {
            chosen = summary
        } else {
            chosen = firstPrompt
        }
        let singleLine = chosen
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !singleLine.isEmpty else { return "" }
        if singleLine.count <= 72 { return singleLine }
        return String(singleLine.prefix(69)) + "…"
    }

    private static func buildContextSummaries(summary: String, workingDirectory: String) -> [String] {
        var out: [String] = []
        if !summary.isEmpty {
            out.append(String(summary.prefix(260)))
        }
        if !workingDirectory.isEmpty {
            let folder = URL(fileURLWithPath: workingDirectory).lastPathComponent
            let lower = folder.lowercased()
            if !folder.isEmpty,
               lower != "/",
               lower != "users",
               lower != "tmp",
               lower != "home",
               folder != NSUserName(),
               !out.contains(folder) {
                out.append(folder)
            }
        }
        return out
    }

    private static func compactPrompts(_ prompts: [String], fallbackFirst: String) -> [String] {
        var list = prompts
        if list.isEmpty && !fallbackFirst.isEmpty {
            list = [fallbackFirst]
        }
        if list.count <= 4 { return list }
        return Array(list.prefix(1)) + Array(list.suffix(3))
    }

    private static func maxTimestamp(_ lhs: String, _ rhs: String) -> String {
        lhs >= rhs ? lhs : rhs
    }

    private static func isoTimestamp(from date: Date) -> String {
        date.formatted(.iso8601)
    }
}
