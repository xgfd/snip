import Foundation
import ImageIO
import NaturalLanguage
import Vision

/// Thread-safe lazy cache for Apple's on-device English `NLEmbedding`.
/// Serializes initialization and distance lookups with `NSLock` (never an
/// unfair spinlock) so strict Swift 6 concurrency passes cleanly.
private final class WordEmbeddingCache: @unchecked Sendable {
    static let shared = WordEmbeddingCache()

    private let lock = NSLock()
    private var loaded = false
    private var embedding: NLEmbedding?

    func cosineDistance(between a: String, and b: String) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        if !loaded {
            embedding = NLEmbedding.wordEmbedding(for: .english)
            loaded = true
        }
        guard let emb = embedding else { return nil }
        return emb.distance(between: a, and: b, distanceType: .cosine)
    }
}

/// Fast, 100% local conversation router for Snip.
///
/// Combines:
///  1. Direct open-conversation title match in captured window title segments
///  2. Created/bookmarked session artifacts (`.url.json`, `.metadata.json`, `.md`)
///  3. Exact structured identifiers (Jira keys, PR numbers, Doc IDs, plus registered extensions)
///  4. Learned `(app, windowTitle)` affinity & per-session vocabulary from prior sends
///  5. Tiered IDF-weighted lexical/prefix overlap + tight cached `NLEmbedding` synonyms
///     across prompt, window title, attachment names, recent session messages, and fallback OCR
///  6. Strict confidence gate — falls back to `New Conversation` when nothing matches.
public enum SessionMatcher {

    public struct MatchResult: Sendable {
        public let session: CascadeSession?
        public let score: Double
        public let reason: String

        public init(session: CascadeSession?, score: Double, reason: String) {
            self.session = session
            self.score = score
            self.reason = reason
        }
    }

    public struct CaptureSignal: Sendable {
        public let appName: String?
        public let bundleID: String?
        public let windowTitle: String?

        public init(appName: String?, bundleID: String?, windowTitle: String?) {
            self.appName = appName
            self.bundleID = bundleID
            self.windowTitle = windowTitle
        }
    }

    public struct QueryInput: Sendable {
        public let backend: CascadeBackend
        public let captures: [CaptureSignal]
        public let attachmentNames: [String]
        public let ocrTexts: [String]
        public let textSnippets: [String]

        public init(
            backend: CascadeBackend,
            captures: [CaptureSignal] = [],
            attachmentNames: [String] = [],
            ocrTexts: [String] = [],
            textSnippets: [String] = []
        ) {
            self.backend = backend
            self.captures = captures
            self.attachmentNames = attachmentNames
            self.ocrTexts = ocrTexts
            self.textSnippets = textSnippets
        }
    }

    private struct AffinityEntry: Codable, Sendable {
        let backend: String
        let appKey: String
        let windowKey: String
        let sessionId: String
        let timestamp: TimeInterval
    }

    private struct SessionVocabEntry: Codable, Sendable {
        let sessionId: String
        var tokens: [String]
        var timestamp: TimeInterval
    }

    private struct StoreSnapshot: Sendable {
        let affinities: [AffinityEntry]
        let vocabBySession: [String: Set<String>]
    }

    public struct RulesExtension: Sendable {
        public var extraIdentifierPatterns: [String]
        public var extraMultiPurposeAppNames: Set<String>
        public var extraGenericWindowTitles: Set<String>
        public var extraStopWords: Set<String>
        public var extraWebAppSuffixes: [String]

        public init(
            extraIdentifierPatterns: [String] = [],
            extraMultiPurposeAppNames: Set<String> = [],
            extraGenericWindowTitles: Set<String> = [],
            extraStopWords: Set<String> = [],
            extraWebAppSuffixes: [String] = []
        ) {
            self.extraIdentifierPatterns = extraIdentifierPatterns
            self.extraMultiPurposeAppNames = extraMultiPurposeAppNames
            self.extraGenericWindowTitles = extraGenericWindowTitles
            self.extraStopWords = extraStopWords
            self.extraWebAppSuffixes = extraWebAppSuffixes
        }
    }

    public struct CompiledRules: Sendable {
        let caseInsensitiveIdentifierRegexes: [NSRegularExpression]
        let multiPurposeAppNames: Set<String>
        let genericWindowTitles: Set<String>
        let stopWords: Set<String>
        let webAppSuffixes: [String]

        public static let publicDefaults = CompiledRules(extension: RulesExtension())

        public init(extension ext: RulesExtension) {
            let extraRegexes = ext.extraIdentifierPatterns.compactMap {
                try? NSRegularExpression(pattern: $0)
            }
            self.caseInsensitiveIdentifierRegexes = SessionMatcher.baseCaseInsensitiveIdentifierRegexes + extraRegexes
            self.multiPurposeAppNames = SessionMatcher.baseMultiPurposeAppNames.union(
                ext.extraMultiPurposeAppNames.map { $0.lowercased() }
            )
            self.genericWindowTitles = SessionMatcher.baseGenericWindowTitles.union(
                ext.extraGenericWindowTitles.map { $0.lowercased() }
            )
            self.stopWords = SessionMatcher.baseStopWords.union(
                ext.extraStopWords.map { $0.lowercased() }
            )
            self.webAppSuffixes = SessionMatcher.baseWebAppSuffixes + ext.extraWebAppSuffixes.map { $0.lowercased() }
        }
    }

    private final class RulesStore: @unchecked Sendable {
        static let shared = RulesStore()

        private let lock = NSLock()
        private var current: CompiledRules = .publicDefaults

        func get() -> CompiledRules {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func set(_ rules: CompiledRules) {
            lock.lock()
            current = rules
            lock.unlock()
        }
    }

    public static var activeRules: CompiledRules {
        RulesStore.shared.get()
    }

    public static func configureRules(_ ext: RulesExtension) {
        RulesStore.shared.set(CompiledRules(extension: ext))
    }

    public static let maxCandidateSessions = 30

    private static let affinityKey = "snip.matcher.windowAffinity.v1"
    private static let vocabKey = "snip.matcher.sessionVocab.v1"
    private static let affinityTTL: TimeInterval = 6 * 3600       // 6 hours
    private static let vocabTTL: TimeInterval = 14 * 24 * 3600    // 14 days

    // Precompiled regexes (hoisted out of hot scoring/tokenization loops).
    private static let camelBoundaryRegex = try! NSRegularExpression(pattern: #"([a-z])([A-Z])"#)
    private static let hyphenSlugRegex = try! NSRegularExpression(pattern: #"\b[a-z0-9]+(?:-[a-z0-9]+)+\b"#)
    private static let unreadPrefixRegex = try! NSRegularExpression(pattern: #"^\(\d+\)\s*"#)
    private static let baseCaseInsensitiveIdentifierRegexes: [NSRegularExpression] = [
        #"\bpr\s*#?\d{2,5}\b"#,
        #"(?:/(?:document|presentation|spreadsheets)/d/)[a-z0-9_-]{18,}"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    /// Case-sensitive Jira-style ticket keys (e.g. `PROJ-1234`) so technical
    /// lowercase strings like `utf-16`, `sha-256`, or `macos-14` never false-match.
    private static let caseSensitiveJiraRegex = try! NSRegularExpression(pattern: #"\b[A-Z]{2,8}-\d{2,6}\b"#)

    /// Multi-purpose apps where app name alone is not specific to one topic
    /// (window title must match for affinity to apply).
    private static let multiPurposeBundleIDs: Set<String> = [
        "com.google.chrome",
        "com.google.chrome.canary",
        "com.apple.safari",
        "company.thebrowser.browser",
        "org.mozilla.firefox",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "com.apple.finder",
        "com.apple.preview",
        "com.microsoft.vscode",
        "com.google.antigravity",
    ]

    private static let baseMultiPurposeAppNames: Set<String> = [
        "google chrome", "safari", "arc", "firefox", "terminal", "iterm2",
        "ghostty", "kitty", "finder", "preview", "code", "visual studio code",
        "antigravity",
    ]

    private static let baseGenericWindowTitles: Set<String> = [
        "google chrome", "chrome", "safari", "arc", "firefox", "terminal", "iterm2",
        "ghostty", "kitty", "finder", "preview", "code", "visual studio code",
        "antigravity", "new tab", "untitled", "start page",
        "about:blank", "home",
    ]

    private static let baseStopWords: Set<String> = [
        "the", "and", "for", "with", "this", "that", "from", "into", "have", "has",
        "had", "did", "just", "make", "want", "need", "does", "dont", "not", "are", "was",
        "were", "can", "will", "would", "should", "could", "please", "fix", "add",
        "remove", "change", "update", "check", "test", "show", "use", "get", "set",
        "run", "new", "all", "one", "two", "also", "when", "here", "there", "what",
        "why", "how", "like", "more", "less", "only", "very", "some", "any", "its",
        "our", "your", "you", "they", "them", "then", "than", "but", "out", "now",
        "still", "keep", "give", "let", "see", "try", "yes", "nope", "yep",
        "image", "images", "screenshot", "screenshots", "window", "region",
        "attached", "attachment", "pasted", "file", "tab", "page", "screen",
        "google", "chrome", "safari", "finder", "terminal", "preview", "macos",
        "http", "https", "www", "com", "org", "net", "html", "png", "jpg", "jpeg",
        "antigravity", "web", "app",
        "outside", "project", "usr", "local", "home", "users", "gemini", "brain",
        "next", "last", "first", "second", "third", "today", "tomorrow", "yesterday",
        "time", "day", "days", "week", "weeks", "month", "months", "year", "years",
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
        "january", "february", "march", "april", "june", "july", "august", "september", "october", "november", "december",
        "morning", "afternoon", "evening", "thanks", "thank", "hello", "hey",
        "good", "great", "nice", "really", "looking", "real", "live", "prime", "season",
        "calendar", "mail", "gmail", "settings", "search", "notes", "visual", "interactive",
    ]

    private static let currentUsernameToken: String = NSUserName().lowercased()

    /// Generic AI/UI/verb meta-words that appear in almost every prompt.
    /// Kept (not hard-dropped) so they can gently break ties, but heavily downweighted
    /// so a single word like "agent" never hijacks an unrelated session.
    private static let genericMetaWords: Set<String> = [
        "agent", "agents", "assistant", "bot", "chat", "chats", "conversation",
        "conversations", "session", "sessions", "prompt", "prompts", "message",
        "messages", "reply", "replies", "thread", "threads", "model", "models",
        "tool", "tools", "task", "tasks", "code", "file", "files", "issue",
        "issues", "error", "errors", "problem", "feature", "create", "created",
        "creating", "using", "used", "made", "work", "working", "help", "find",
        "review", "draft", "status", "summary", "link", "links",
        "which", "where", "about", "after", "before", "being", "thing", "things",
        "click", "open", "close", "send", "sending", "button", "icon",
        "daily", "weekly", "monthly", "sync", "install", "build", "pull",
        "done", "verified", "installed", "reinstalled", "updated", "rebuilt",
        "running", "warning", "warnings", "complete", "completed", "finished",
        "fixed", "changes", "changed", "current", "currently", "checked",
        "matched", "matching", "ready", "clean", "cleanly",
        "video", "story", "stories", "plan", "plans", "release", "releases",
    ]

    private static let allowedShortTokens: Set<String> = [
        "db", "pr", "cl", "ui", "ux", "qa", "ai", "ml", "os", "pa", "wg", "ls",
        "id", "ok", "io", "ip", "v1", "v2", "v3", "s1", "s2", "s3", "p0", "p1",
    ]

    // MARK: - Candidate Selection & OCR Fallback Gating

    /// Returns the most recently active sessions (by `max(lastUserViewTime, lastModified)`)
    /// used for both background context indexing and live auto-routing.
    public static func recentCandidateSessions(
        from sessions: [CascadeSession],
        limit: Int = maxCandidateSessions
    ) -> [CascadeSession] {
        let ordered = sessions.sorted { lhs, rhs in
            let lt = max(lhs.lastUserViewTime, lhs.lastModified)
            let rt = max(rhs.lastUserViewTime, rhs.lastModified)
            return lt > rt
        }
        return Array(ordered.prefix(limit))
    }

    /// Vision OCR is a fallback only: skip it when a window capture already has a
    /// distinctive window title or comes from a dedicated (non-browser/terminal) app.
    public static func needsOCRFallback(
        appName: String?,
        bundleID: String?,
        windowTitle: String?,
        rules: CompiledRules? = nil
    ) -> Bool {
        let active = rules ?? activeRules
        if normalizeForArtifactMatch(windowTitle, appName: appName, rules: active).count >= 5 {
            return false
        }
        if let app = appName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !app.isEmpty,
           !isMultiPurpose(bundleID: bundleID, appName: app, rules: active) {
            return false
        }
        return true
    }

    private static let genericImageNames: Set<String> = [
        "pasted image", "pasted screenshot", "image", "screenshot", "photo", "capture", "snip", "clipboard",
    ]

    private static let genericImagePrefixes: [String] = [
        "screenshot ", "screenshot_", "screenshot-", "screen shot ", "screen-shot-",
        "cleanshot ", "img_", "dsc_", "pxl_", "media_", "uploaded_media_",
    ]

    private static let baseWebAppSuffixes: [String] = [
        " - google slides",
        " - google docs",
        " - google sheets",
        " - google forms",
        " - google drive",
        " - google meet",
        " - google chat",
        " - gmail",
        " - github",
    ]

    private static let browserWindowSuffixes: [String] = [
        " - Google Chrome",
        " — Mozilla Firefox",
        " - Safari",
        " - Arc",
        " - Brave",
        " - Microsoft Edge",
        " 🔊",
        " 🔇",
    ]

    /// Vision OCR is a fallback only for generic pasted/auto-named images; skip it
    /// when a dropped/picked image already has a descriptive filename.
    public static func needsOCRFallback(imageName: String, rules: CompiledRules? = nil) -> Bool {
        let active = rules ?? activeRules
        let lower = imageName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let stem = (lower as NSString).deletingPathExtension
        if stem.isEmpty { return true }
        if genericImageNames.contains(stem) { return true }
        for prefix in genericImagePrefixes {
            if stem.hasPrefix(prefix) { return true }
        }
        return extractTokens(from: stem, rules: active).filter { !genericMetaWords.contains($0) }.isEmpty
    }

    // MARK: - Fast On-Device Vision OCR

    public static func recognizeText(fromImageAt url: URL) async -> String {
        await Task.detached(priority: .utility) {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                return ""
            }
            return runFastOCR(on: cgImage)
        }.value
    }

    public static func recognizeText(fromPNGData data: Data) async -> String {
        await Task.detached(priority: .utility) {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                return ""
            }
            return runFastOCR(on: cgImage)
        }.value
    }

    private static func runFastOCR(on cgImage: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.015

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return ""
        }
        guard let observations = request.results else { return "" }
        var pieces: [String] = []
        var totalChars = 0
        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let s = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty else { continue }
            pieces.append(s)
            totalChars += s.count + 1
            if totalChars >= 700 { break }
        }
        return pieces.joined(separator: " ")
    }

    // MARK: - Persistent Affinity & Learned Session Vocabulary

    @MainActor
    private static func resolveDefaults(suiteName: String?) -> UserDefaults {
        if let suiteName, let custom = UserDefaults(suiteName: suiteName) {
            return custom
        }
        return .standard
    }

    @MainActor
    public static func recordSend(
        backend: CascadeBackend,
        captures: [CaptureSignal],
        ocrTexts: [String],
        sessionId: String,
        suiteName: String? = nil,
        now: TimeInterval = Date().timeIntervalSince1970,
        rules: CompiledRules? = nil
    ) {
        guard !sessionId.isEmpty else { return }
        let active = rules ?? activeRules
        let defaults = resolveDefaults(suiteName: suiteName)

        // 1. Update window affinity entries (governed by affinityTTL).
        var affinities = loadAffinities(now: now, defaults: defaults)
        for cap in captures {
            let appKey = normalizeAppKey(bundleID: cap.bundleID, appName: cap.appName)
            let winKey = normalizeWindowTitle(cap.windowTitle, appName: cap.appName, rules: active)
            guard !appKey.isEmpty || !winKey.isEmpty else { continue }
            if isMultiPurpose(bundleID: cap.bundleID, appName: cap.appName, rules: active) && winKey.isEmpty {
                continue
            }
            affinities.removeAll {
                $0.backend == backend.rawValue && $0.appKey == appKey && $0.windowKey == winKey
            }
            affinities.append(AffinityEntry(
                backend: backend.rawValue,
                appKey: appKey,
                windowKey: winKey,
                sessionId: sessionId,
                timestamp: now
            ))
        }
        if affinities.count > 40 {
            affinities = Array(affinities.suffix(40))
        }
        if let encoded = try? JSONEncoder().encode(affinities) {
            defaults.set(encoded, forKey: affinityKey)
        }

        // 2. Update learned per-session token vocabulary from captured OCR
        //    (window titles stay in short-TTL affinities so stale tabs expire cleanly).
        var newTokens = Set<String>()
        for ocr in ocrTexts.prefix(3) {
            newTokens.formUnion(extractTokens(from: ocr, rules: active).sorted().prefix(12))
        }

        if !newTokens.isEmpty {
            let orderedNewTokens = newTokens.sorted()
            var vocabs = loadVocabs(now: now, defaults: defaults)
            if let idx = vocabs.firstIndex(where: { $0.sessionId == sessionId }) {
                var merged = vocabs[idx].tokens
                for tok in orderedNewTokens where !merged.contains(tok) {
                    merged.append(tok)
                }
                if merged.count > 60 { merged = Array(merged.suffix(60)) }
                vocabs[idx].tokens = merged
                vocabs[idx].timestamp = now
            } else {
                vocabs.append(SessionVocabEntry(
                    sessionId: sessionId,
                    tokens: Array(orderedNewTokens.prefix(60)),
                    timestamp: now
                ))
            }
            if vocabs.count > 40 {
                vocabs.sort { $0.timestamp > $1.timestamp }
                vocabs = Array(vocabs.prefix(40))
            }
            if let encoded = try? JSONEncoder().encode(vocabs) {
                defaults.set(encoded, forKey: vocabKey)
            }
        }
    }

    @MainActor
    private static func loadAffinities(now: TimeInterval, defaults: UserDefaults) -> [AffinityEntry] {
        guard let data = defaults.data(forKey: affinityKey),
              let decoded = try? JSONDecoder().decode([AffinityEntry].self, from: data) else {
            return []
        }
        return decoded.filter { now - $0.timestamp <= affinityTTL }
    }

    @MainActor
    private static func loadVocabs(now: TimeInterval, defaults: UserDefaults) -> [SessionVocabEntry] {
        guard let data = defaults.data(forKey: vocabKey),
              let decoded = try? JSONDecoder().decode([SessionVocabEntry].self, from: data) else {
            return []
        }
        return decoded.filter { now - $0.timestamp <= vocabTTL }
    }

    @MainActor
    private static func snapshotStore(now: TimeInterval, defaults: UserDefaults) -> StoreSnapshot {
        let affinities = loadAffinities(now: now, defaults: defaults)
        let vocabs = loadVocabs(now: now, defaults: defaults)
        var map: [String: Set<String>] = [:]
        for v in vocabs {
            map[v.sessionId] = Set(v.tokens)
        }
        return StoreSnapshot(affinities: affinities, vocabBySession: map)
    }

    // MARK: - Best Match Scoring (Background Async)

    public static func bestMatch(
        input: QueryInput,
        sessions: [CascadeSession],
        contexts: [String: SessionContext] = [:],
        suiteName: String? = nil,
        now: TimeInterval = Date().timeIntervalSince1970,
        rules: CompiledRules? = nil
    ) async -> MatchResult {
        guard !sessions.isEmpty else {
            return MatchResult(session: nil, score: 0, reason: "No sessions available — New Conversation")
        }
        let resolvedRules = rules ?? activeRules
        let store = await MainActor.run {
            snapshotStore(now: now, defaults: resolveDefaults(suiteName: suiteName))
        }
        return await Task.detached(priority: .userInitiated) {
            scoreSessions(
                input: input,
                sessions: sessions,
                contexts: contexts,
                store: store,
                now: now,
                rules: resolvedRules
            )
        }.value
    }

    private static func scoreSessions(
        input: QueryInput,
        sessions: [CascadeSession],
        contexts: [String: SessionContext],
        store: StoreSnapshot,
        now: TimeInterval,
        rules: CompiledRules
    ) -> MatchResult {
        // Gather weighted query tokens across captured sources (window titles, attachments, OCR, text snippets).
        var windowTokens = Set<String>()
        for cap in input.captures {
            let winKey = normalizeWindowTitle(cap.windowTitle, appName: cap.appName, rules: rules)
            if !winKey.isEmpty, let wt = cap.windowTitle {
                windowTokens.formUnion(extractTokens(from: wt, rules: rules))
            }
            if let app = cap.appName, !isMultiPurpose(bundleID: cap.bundleID, appName: app, rules: rules) {
                windowTokens.formUnion(extractTokens(from: app, rules: rules))
            }
        }
        for name in input.attachmentNames {
            windowTokens.formUnion(extractTokens(from: name, rules: rules))
        }
        let distinctiveWindowTokens = windowTokens.filter { !genericMetaWords.contains($0) }

        var ocrTokens = Set<String>()
        for text in input.ocrTexts {
            ocrTokens.formUnion(extractTokens(from: text, rules: rules))
        }
        for snippet in input.textSnippets {
            ocrTokens.formUnion(extractTokens(from: String(snippet.prefix(400)), rules: rules))
        }

        // Structured IDs (Jira, PR #NN, Doc IDs, plus registered extensions) across captured query text.
        var allQueryTextParts: [String] = []
        allQueryTextParts.append(contentsOf: input.captures.compactMap(\.windowTitle))
        allQueryTextParts.append(contentsOf: input.attachmentNames)
        allQueryTextParts.append(contentsOf: input.ocrTexts)
        allQueryTextParts.append(contentsOf: input.textSnippets.map { String($0.prefix(400)) })
        let queryIDs = extractIdentifiers(from: allQueryTextParts.joined(separator: " "), rules: rules)

        let candidates = recentCandidateSessions(from: sessions, limit: maxCandidateSessions)

        struct SessionProfile {
            let session: CascadeSession
            let artifacts: [SessionArtifact]
            let titleOnlyTokens: Set<String>
            let primaryTokens: Set<String>
            let primarySorted: [String]
            let secondaryTokens: Set<String>
            let secondarySorted: [String]
            let messageTokens: Set<String>
            let messageSorted: [String]
            let ids: Set<String>
        }

        var docFreq: [String: Int] = [:]
        var profiles: [SessionProfile] = []
        profiles.reserveCapacity(candidates.count)

        for s in candidates {
            let ctx = contexts[s.id]
            let arts = ctx?.artifacts ?? []

            let titleOnly = extractTokens(from: [s.title, s.summary].filter { !$0.isEmpty }.joined(separator: " "), rules: rules)
            var primary = titleOnly
            var secondary = store.vocabBySession[s.id] ?? []
            var msgToks = Set<String>()
            var idParts: [String] = [s.title, s.summary]

            for art in arts {
                idParts.append(art.title)
                if !art.url.isEmpty { idParts.append(art.url) }
                let toks = extractTokens(from: art.title, rules: rules)
                if art.userFacing {
                    primary.formUnion(toks)
                } else {
                    secondary.formUnion(toks)
                }
            }
            for sum in ctx?.summaries ?? [] {
                idParts.append(sum)
                secondary.formUnion(extractTokens(from: sum, rules: rules))
            }
            for p in ctx?.prompts ?? [] {
                idParts.append(p)
                msgToks.formUnion(extractTokens(from: p, rules: rules))
            }
            for r in ctx?.replies ?? [] {
                idParts.append(r)
                msgToks.formUnion(extractTokens(from: r, rules: rules))
            }

            let ids = extractIdentifiers(from: idParts.joined(separator: " "), rules: rules)
            for tok in primary.union(secondary) {
                docFreq[tok, default: 0] += 1
            }
            profiles.append(SessionProfile(
                session: s,
                artifacts: arts,
                titleOnlyTokens: titleOnly,
                primaryTokens: primary,
                primarySorted: primary.sorted(),
                secondaryTokens: secondary,
                secondarySorted: secondary.sorted(),
                messageTokens: msgToks,
                messageSorted: msgToks.sorted(),
                ids: ids
            ))
        }

        func idf(_ token: String) -> Double {
            let df = max(docFreq[token] ?? 1, 1)
            return 1.0 / (1.0 + 0.55 * log(Double(df)))
        }

        var queryTokenWeights: [String: Double] = [:]
        for t in ocrTokens { queryTokenWeights[t] = max(queryTokenWeights[t] ?? 0, 0.70) }
        for t in windowTokens { queryTokenWeights[t] = max(queryTokenWeights[t] ?? 0, 1.15) }

        struct Scored {
            let session: CascadeSession
            let score: Double
            let titleWindowScore: Double
            let artifactScore: Double
            let hasIDMatch: Bool
            let reason: String
        }

        var recencyRank: [String: Int] = [:]
        for (rank, sess) in candidates.enumerated() {
            recencyRank[sess.id] = rank
        }

        var scored: [Scored] = []
        scored.reserveCapacity(profiles.count)

        for profile in profiles {
            let sid = profile.session.id

            // 1. Exact structured identifier match.
            let idOverlap = !queryIDs.isEmpty && !queryIDs.isDisjoint(with: profile.ids)
            let idScore: Double = idOverlap ? 1.25 : 0.0

            // 1b. Direct session title match inside a captured window title segment.
            let titleWindowScore = computeSessionTitleMatch(
                sessionTitle: profile.session.title,
                captures: input.captures,
                rules: rules
            )

            // 2. Direct created/bookmarked artifact match against window titles & OCR.
            let artMatch = computeArtifactMatch(
                artifacts: profile.artifacts,
                captures: input.captures,
                ocrTexts: input.ocrTexts,
                ocrTokens: ocrTokens,
                rules: rules
            )
            let artifactScore = artMatch.score

            // 3. Tiered lexical + prefix + tight cached word-embedding overlap.
            // Track the strongest contribution per target session token so scoring
            // is 100% deterministic (independent of Dictionary hash iteration order).
            var bestContributionByTarget: [String: Double] = [:]
            var matchedDistinctiveTitleTokens = Set<String>()
            var matchedDistinctiveQueryTokens = Set<String>()
            var matchedPrimaryCount = 0
            let distinctiveTitleTokens = profile.titleOnlyTokens.filter { !genericMetaWords.contains($0) }

            func isBetterCandidate(
                sim: Double,
                token: String,
                than currentSim: Double,
                currentToken: String?
            ) -> Bool {
                if sim != currentSim { return sim > currentSim }
                guard let cur = currentToken else { return true }
                let lhsTitle = distinctiveTitleTokens.contains(token)
                let rhsTitle = distinctiveTitleTokens.contains(cur)
                if lhsTitle != rhsTitle { return lhsTitle }
                let lhsGeneric = genericMetaWords.contains(token)
                let rhsGeneric = genericMetaWords.contains(cur)
                if lhsGeneric != rhsGeneric { return !lhsGeneric }
                let lhsIdf = idf(token)
                let rhsIdf = idf(cur)
                if abs(lhsIdf - rhsIdf) > 1e-12 { return lhsIdf > rhsIdf }
                return token < cur
            }

            for (qTok, srcWeight) in queryTokenWeights {
                var bestMatch = 0.0
                var bestTargetToken: String? = nil
                var matchedInPrimary = false

                // Tier 1: session title/summary + created (userFacing) artifact titles (1.0x).
                if profile.primaryTokens.contains(qTok) {
                    bestMatch = 1.0
                    bestTargetToken = qTok
                    matchedInPrimary = true
                } else {
                    for sTok in profile.primarySorted {
                        let sim = tokenSimilarity(qTok, sTok, useEmbedding: true)
                        if sim > 0 && isBetterCandidate(sim: sim, token: sTok, than: bestMatch, currentToken: bestTargetToken) {
                            bestMatch = sim
                            bestTargetToken = sTok
                            matchedInPrimary = true
                        }
                    }
                }
                // Tier 2: passive artifact titles + artifact summaries + learned vocab (0.72x, lexical/prefix only).
                if bestMatch < 0.99 {
                    if profile.secondaryTokens.contains(qTok) {
                        let sim = 0.72
                        if isBetterCandidate(sim: sim, token: qTok, than: bestMatch, currentToken: bestTargetToken) {
                            bestMatch = sim
                            bestTargetToken = qTok
                            matchedInPrimary = false
                        }
                    } else {
                        for sTok in profile.secondarySorted {
                            let sim = tokenSimilarity(qTok, sTok, useEmbedding: false) * 0.72
                            if sim > 0 && isBetterCandidate(sim: sim, token: sTok, than: bestMatch, currentToken: bestTargetToken) {
                                bestMatch = sim
                                bestTargetToken = sTok
                                matchedInPrimary = false
                            }
                        }
                    }
                }
                // Tier 3: recent user prompts + assistant replies (0.48x, lexical/prefix only).
                if bestMatch < 0.72 {
                    if profile.messageTokens.contains(qTok) {
                        let sim = 0.48
                        if isBetterCandidate(sim: sim, token: qTok, than: bestMatch, currentToken: bestTargetToken) {
                            bestMatch = sim
                            bestTargetToken = qTok
                            matchedInPrimary = false
                        }
                    } else {
                        for mTok in profile.messageSorted {
                            let sim = tokenSimilarity(qTok, mTok, useEmbedding: false) * 0.48
                            if sim > 0 && isBetterCandidate(sim: sim, token: mTok, than: bestMatch, currentToken: bestTargetToken) {
                                bestMatch = sim
                                bestTargetToken = mTok
                                matchedInPrimary = false
                            }
                        }
                    }
                }

                if bestMatch > 0, let targetTok = bestTargetToken {
                    let isGeneric = genericMetaWords.contains(qTok) || genericMetaWords.contains(targetTok)
                    if !isGeneric && bestMatch >= 0.48 {
                        matchedDistinctiveQueryTokens.insert(qTok)
                        if matchedInPrimary {
                            matchedPrimaryCount += 1
                        }
                    }
                    if !isGeneric && bestMatch >= 0.75 && distinctiveTitleTokens.contains(targetTok) {
                        matchedDistinctiveTitleTokens.insert(targetTok)
                    }
                    let metaScale = isGeneric ? 0.15 : 1.0
                    let lengthScale = (targetTok.count >= 4 || containsCJK(targetTok)) ? 1.0 : 0.78
                    let tokenWeight = idf(targetTok) * lengthScale * metaScale
                    let contribution = bestMatch * srcWeight * tokenWeight * 0.48
                    bestContributionByTarget[targetTok] = max(bestContributionByTarget[targetTok] ?? 0, contribution)
                }
            }
            var contentScore = bestContributionByTarget.values.reduce(0, +)
            if !matchedDistinctiveTitleTokens.isEmpty && !distinctiveTitleTokens.isEmpty {
                let coverage = Double(matchedDistinctiveTitleTokens.count) / Double(distinctiveTitleTokens.count)
                contentScore += 0.14 * coverage
            }
            // A single incidental match in secondary summaries/replies (with 0 title/primary hits)
            // should never cross the confidence gate on its own.
            if matchedPrimaryCount == 0 && matchedDistinctiveQueryTokens.count <= 1 {
                contentScore = min(contentScore, 0.36)
            }
            // When matching on window title without direct title/artifact hits and the window has >= 3 atomic
            // words, damp weak partial hits (< 35% of window words matched, or <= 50% with
            // zero session-title matches so a rejected artifact prefix can't leak through).
            if titleWindowScore == 0 && artifactScore == 0 {
                let atomicWindowTokens = distinctiveWindowTokens.filter { !$0.contains("-") }
                if atomicWindowTokens.count >= 3 {
                    let winMatched = atomicWindowTokens.intersection(matchedDistinctiveQueryTokens).count
                    let winCov = Double(winMatched) / Double(atomicWindowTokens.count)
                    if (winCov < 0.35 && matchedDistinctiveTitleTokens.count < 2)
                        || (winCov <= 0.50 && matchedDistinctiveTitleTokens.count == 0) {
                        contentScore *= 0.45
                    }
                }
            }
            contentScore = min(contentScore, 1.35)

            // 4. Learned window/app affinity.
            let affinityScore = computeAffinity(
                for: sid,
                backend: input.backend.rawValue,
                captures: input.captures,
                affinities: store.affinities,
                now: now,
                rules: rules
            )

            // 5. Gentle recency tie-breaker (ONLY if there is already a real match signal).
            let rawSignal = idScore + titleWindowScore + artifactScore + contentScore + affinityScore
            let recencyBonus: Double
            if rawSignal >= 0.30, let rank = recencyRank[sid] {
                recencyBonus = max(0, 0.06 * (1.0 - Double(rank) / Double(max(candidates.count, 1))))
            } else {
                recencyBonus = 0
            }

            let total = rawSignal + recencyBonus
            let reason: String
            if titleWindowScore >= 1.0 {
                reason = "Conversation open in window"
            } else if artifactScore >= 0.75 {
                reason = artMatch.userFacing ? "Created this doc/page" : "Matched session link/doc"
            } else if idOverlap {
                reason = "Matched ticket/ID"
            } else if contentScore >= affinityScore && contentScore >= 0.40 {
                reason = "Matched window & screenshot"
            } else if affinityScore >= 0.40 {
                reason = "Matched recent window"
            } else {
                reason = "Matched context"
            }

            scored.append(Scored(
                session: profile.session,
                score: total,
                titleWindowScore: titleWindowScore,
                artifactScore: artifactScore,
                hasIDMatch: idOverlap,
                reason: reason
            ))
        }

        scored.sort { $0.score > $1.score }
        guard let top = scored.first else {
            return MatchResult(session: nil, score: 0, reason: "No matching chat — New Conversation")
        }

        let secondScore = scored.count > 1 ? scored[1].score : 0.0
        let threshold = 0.54
        let strongThreshold = 0.78
        let minMargin = 0.08

        if top.score >= threshold && (top.score >= strongThreshold || top.hasIDMatch || top.titleWindowScore >= 1.0 || top.artifactScore >= 0.85 || (top.score - secondScore) >= minMargin) {
            return MatchResult(session: top.session, score: top.score, reason: top.reason)
        }

        return MatchResult(
            session: nil,
            score: top.score,
            reason: "No close match — New Conversation"
        )
    }

    // MARK: - Signal Sub-Scorers

    /// Matches a session's title directly against segments of a captured window title.
    private static func computeSessionTitleMatch(
        sessionTitle: String,
        captures: [CaptureSignal],
        rules: CompiledRules
    ) -> Double {
        let normTitle = sessionTitle
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "…", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let minTitleLen = containsCJK(normTitle) ? 2 : 4
        guard normTitle.count >= minTitleLen, !rules.genericWindowTitles.contains(normTitle) else { return 0 }

        var best = 0.0
        for cap in captures {
            guard let rawWin = cap.windowTitle, !rawWin.isEmpty else { continue }
            var candidates = splitWindowTitleSegments(rawWin)
            let lowerRaw = rawWin.lowercased()
            if !lowerRaw.isEmpty {
                candidates.append(lowerRaw)
            }
            for seg in candidates {
                let minSegLen = containsCJK(seg) ? 2 : 4
                guard seg.count >= minSegLen, !rules.genericWindowTitles.contains(seg) else { continue }
                if seg == normTitle {
                    best = max(best, 1.65)
                } else if seg == lowerRaw {
                    if lowerRaw.contains(" - \(normTitle) - ") ||
                       lowerRaw.hasPrefix("\(normTitle) - ") ||
                       lowerRaw.hasSuffix(" - \(normTitle)") ||
                       lowerRaw.contains(" - \(normTitle) |") {
                        best = max(best, 1.65)
                    }
                } else {
                    let minPrefixLen = (containsCJK(seg) && containsCJK(normTitle)) ? 4 : 10
                    if min(seg.count, normTitle.count) >= minPrefixLen &&
                        (seg.hasPrefix(normTitle) || normTitle.hasPrefix(seg)) {
                        best = max(best, 1.35)
                    }
                }
            }
        }
        return best
    }

    private static func splitWindowTitleSegments(_ title: String) -> [String] {
        var s = title
        for sep in [" — ", " – ", " - ", " | ", " · "] {
            s = s.replacingOccurrences(of: sep, with: "\u{1F}")
        }
        return s.split(separator: "\u{1F}")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    private static func computeArtifactMatch(
        artifacts: [SessionArtifact],
        captures: [CaptureSignal],
        ocrTexts: [String],
        ocrTokens: Set<String>,
        rules: CompiledRules
    ) -> (score: Double, userFacing: Bool) {
        guard !artifacts.isEmpty else { return (0, false) }

        var bestScore = 0.0
        var bestUserFacing = false

        let normWindows: [(text: String, tokens: Set<String>)] = captures.compactMap { cap in
            let norm = normalizeForArtifactMatch(cap.windowTitle, appName: cap.appName, rules: rules)
            guard norm.count >= (containsCJK(norm) ? 2 : 5) else { return nil }
            let toks = extractTokens(from: norm, rules: rules).filter { !genericMetaWords.contains($0) }
            return (norm, toks)
        }

        let combinedOCRLower = ocrTexts.joined(separator: " ").lowercased()
        let distinctiveOCRTokens = ocrTokens.filter { !genericMetaWords.contains($0) }

        for art in artifacts {
            let normArt = normalizeForArtifactMatch(art.title, rules: rules)
            guard normArt.count >= (containsCJK(normArt) ? 2 : 5) else { continue }
            let artTokens = extractTokens(from: normArt, rules: rules).filter { !genericMetaWords.contains($0) }
            let uf = art.userFacing

            var candidate = 0.0
            for win in normWindows {
                if win.text == normArt {
                    candidate = max(candidate, uf ? 1.45 : 0.95)
                    continue
                }
                let shorter = min(win.text.count, normArt.count)
                let longer = max(win.text.count, normArt.count)
                if shorter >= 10 && (win.text.contains(normArt) || normArt.contains(win.text)) {
                    let ratio = Double(shorter) / Double(longer)
                    let sharedCount = win.tokens.intersection(artTokens).count
                    if ratio >= 0.40 || sharedCount >= 3 {
                        candidate = max(candidate, uf ? 1.18 : 0.78)
                        continue
                    }
                }
                if !win.tokens.isEmpty && !artTokens.isEmpty {
                    let shared = win.tokens.intersection(artTokens)
                    let unionCount = win.tokens.union(artTokens).count
                    let jaccard = unionCount > 0 ? Double(shared.count) / Double(unionCount) : 0
                    let winCoverage = Double(shared.count) / Double(win.tokens.count)
                    let artCoverage = Double(shared.count) / Double(artTokens.count)
                    if (shared.count >= 3 && jaccard >= 0.45 && min(winCoverage, artCoverage) >= 0.50) ||
                       (shared.count >= 3 && max(winCoverage, artCoverage) >= 0.75) ||
                       (shared.count >= 2 && jaccard >= 0.55) {
                        candidate = max(candidate, uf ? 0.92 : 0.58)
                    }
                }
            }

            if uf && candidate < 0.88 && !combinedOCRLower.isEmpty {
                if normArt.count >= 16 && combinedOCRLower.contains(normArt) {
                    candidate = max(candidate, 1.05)
                } else if artTokens.count >= 3 {
                    let sharedOCR = distinctiveOCRTokens.intersection(artTokens)
                    let cov = Double(sharedOCR.count) / Double(artTokens.count)
                    if sharedOCR.count >= 3 && cov >= 0.45 {
                        candidate = max(candidate, 0.88)
                    }
                }
            }

            if candidate > bestScore {
                bestScore = candidate
                bestUserFacing = uf
            }
        }
        return (bestScore, bestUserFacing)
    }

    private static func computeAffinity(
        for sessionId: String,
        backend: String,
        captures: [CaptureSignal],
        affinities: [AffinityEntry],
        now: TimeInterval,
        rules: CompiledRules
    ) -> Double {
        let matchingEntries = affinities.filter { $0.backend == backend && $0.sessionId == sessionId }
        guard !matchingEntries.isEmpty else { return 0 }

        var best = 0.0
        for cap in captures {
            let appKey = normalizeAppKey(bundleID: cap.bundleID, appName: cap.appName)
            let winKey = normalizeWindowTitle(cap.windowTitle, appName: cap.appName, rules: rules)
            let genericApp = isMultiPurpose(bundleID: cap.bundleID, appName: cap.appName, rules: rules)

            for entry in matchingEntries {
                let age = max(0, now - entry.timestamp)
                let decay = max(0, 1.0 - age / affinityTTL)
                guard decay > 0 else { continue }

                if !winKey.isEmpty && !entry.windowKey.isEmpty {
                    if winKey == entry.windowKey {
                        best = max(best, 0.72 * decay)
                    } else if winKey.hasPrefix(entry.windowKey) || entry.windowKey.hasPrefix(winKey) {
                        best = max(best, 0.56 * decay)
                    }
                } else if !genericApp && !appKey.isEmpty && entry.appKey == appKey {
                    best = max(best, 0.58 * decay)
                }
            }
        }
        return best
    }

    private static func tokenSimilarity(_ a: String, _ b: String, useEmbedding: Bool) -> Double {
        if a == b { return 1.0 }
        if a.count >= 4 && b.count >= 4 {
            if a.hasPrefix(b) || b.hasPrefix(a) {
                let shorter = Double(min(a.count, b.count))
                let longer = Double(max(a.count, b.count))
                if shorter / longer >= 0.65 { return 0.85 }
            }
            if useEmbedding, let dist = WordEmbeddingCache.shared.cosineDistance(between: a, and: b) {
                // Empirically calibrated on macOS NLEmbedding: tight synonyms sit < 0.94.
                if dist > 0 && dist < 0.94 {
                    return 0.55 * (1.0 - (dist / 0.94) * 0.35)
                }
            }
        }
        return 0.0
    }

    // MARK: - Text Normalization Helpers

    private static func extractIdentifiers(from text: String, rules: CompiledRules) -> Set<String> {
        var out = Set<String>()

        let nsOrig = text as NSString
        let fullOrig = NSRange(location: 0, length: nsOrig.length)
        for m in caseSensitiveJiraRegex.matches(in: text, range: fullOrig) {
            out.insert(nsOrig.substring(with: m.range).lowercased())
        }

        let lower = text.lowercased()
        let ns = lower as NSString
        let full = NSRange(location: 0, length: ns.length)
        for rx in rules.caseInsensitiveIdentifierRegexes {
            for m in rx.matches(in: lower, range: full) {
                let norm = ns.substring(with: m.range)
                    .replacingOccurrences(of: " ", with: "")
                    .replacingOccurrences(of: "#", with: "")
                out.insert(norm)
            }
        }
        return out
    }

    private static func extractTokens(from text: String, rules: CompiledRules) -> Set<String> {
        guard !text.isEmpty else { return [] }
        let ns = text as NSString
        let spacedCamel = camelBoundaryRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: "$1 $2"
        )

        let lower = spacedCamel.lowercased()
        var out = Set<String>()

        let nsLower = lower as NSString
        for m in hyphenSlugRegex.matches(in: lower, range: NSRange(location: 0, length: nsLower.length)) {
            let slug = nsLower.substring(with: m.range)
            if slug.count >= 5 { out.insert(slug) }
        }

        let parts = lower.components(separatedBy: CharacterSet.alphanumerics.inverted)
        for raw in parts {
            guard !raw.isEmpty else { continue }
            if raw.allSatisfy(\.isNumber) {
                if let n = Int(raw), n >= 1990 && n <= 2099 { continue }
                if raw.count >= 4 { out.insert(raw) }
                continue
            }
            if raw.count == 2 {
                if allowedShortTokens.contains(raw) || containsCJK(raw) { out.insert(raw) }
                continue
            }
            if raw.count >= 3 && !rules.stopWords.contains(raw) && raw != currentUsernameToken {
                out.insert(raw)
            }
        }
        return out
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x4E00...0x9FFF, // CJK Unified Ideographs
                 0x3400...0x4DBF, // CJK Unified Ideographs Extension A
                 0xF900...0xFAFF, // CJK Compatibility Ideographs
                 0x3040...0x309F, // Hiragana
                 0x30A0...0x30FF, // Katakana
                 0xAC00...0xD7AF: // Hangul Syllables
                return true
            default:
                return false
            }
        }
    }

    private static func isMultiPurpose(bundleID: String?, appName: String?, rules: CompiledRules) -> Bool {
        if let bid = bundleID?.lowercased() {
            if multiPurposeBundleIDs.contains(bid) { return true }
            if bid.hasPrefix("com.google.chrome.app.") { return true }
        }
        if let name = appName?.lowercased(), rules.multiPurposeAppNames.contains(name) {
            return true
        }
        return false
    }

    private static func normalizeAppKey(bundleID: String?, appName: String?) -> String {
        if let bid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !bid.isEmpty {
            return bid.lowercased()
        }
        return appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    private static func normalizeForArtifactMatch(_ title: String?, appName: String? = nil, rules: CompiledRules) -> String {
        var s = normalizeWindowTitle(title, appName: appName, rules: rules)
        guard !s.isEmpty else { return "" }
        var stripped = true
        while stripped {
            stripped = false
            for suffix in rules.webAppSuffixes where s.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                stripped = true
            }
        }
        return rules.genericWindowTitles.contains(s) ? "" : s
    }

    private static func normalizeWindowTitle(_ title: String?, appName: String? = nil, rules: CompiledRules) -> String {
        guard var s = title?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            return ""
        }
        s = unreadPrefixRegex.stringByReplacingMatches(
            in: s,
            range: NSRange(location: 0, length: (s as NSString).length),
            withTemplate: ""
        )
        var stripped = true
        while stripped {
            stripped = false
            for suffix in browserWindowSuffixes where s.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                stripped = true
            }
        }
        let cleaned = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if rules.genericWindowTitles.contains(cleaned) {
            return ""
        }
        if let app = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !app.isEmpty, cleaned == app, rules.multiPurposeAppNames.contains(app) {
            return ""
        }
        return cleaned
    }
}
