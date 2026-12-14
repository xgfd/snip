import AppKit
import Foundation
import SnipCore

/// Launches interactive CLI agent sessions (Claude Code `claude` and OpenAI
/// Codex CLI `codex`) with recent local session listing, SessionMatcher context
/// indexing, image/file attachments, and Terminal/iTerm2 handoff.
@MainActor
public final class CLIBackendProvider: AgentBackendProvider {

    public static let claudeCode = CLIBackendProvider(
        backend: .claudeCLI,
        kind: .claudeCode
    )

    public static let codex = CLIBackendProvider(
        backend: .codexCLI,
        kind: .codex
    )

    public enum CLIError: LocalizedError {
        case executableNotFound(String)
        case emptyPayload
        case scriptWriteFailed(String)
        case terminalLaunchFailed(String)

        public var errorDescription: String? {
            switch self {
            case .executableNotFound(let name):
                return "Could not find the `\(name)` CLI executable on this Mac."
            case .emptyPayload:
                return "Nothing to send."
            case .scriptWriteFailed(let detail):
                return "Could not prepare CLI attachments: \(detail)"
            case .terminalLaunchFailed(let detail):
                return "Could not open Terminal for CLI session: \(detail)"
            }
        }
    }

    public let backend: CascadeBackend
    public let kind: CLIAgentKind
    public let isDesktopPasteOnly = false
    public let supportsLocalAppFallback = false
    public let supportsReconnectRetry = false
    public let isConfiguredForAutoFallback = false
    public let unconfiguredErrorMessage: String? = nil
    public let shouldOpenAfterSend = true
    public let showsConnectionWarnings = false

    private var cachedExecutablePath: String?
    private var executableCheckedAt: Date = .distantPast
    private let executableCacheTTL: TimeInterval = 10.0

    private var cachedContexts: [String: SessionContext] = [:]
    private var contextsLoadedAt: Date = .distantPast
    private let contextsCacheTTL: TimeInterval = 15.0

    private var defaultWorkingDirectoryKey: String {
        "snip.cli.defaultDir.\(backend.rawValue)"
    }

    public init(backend: CascadeBackend, kind: CLIAgentKind) {
        self.backend = backend
        self.kind = kind
    }

    public var isAvailable: Bool {
        resolvedExecutablePath() != nil
    }

    public var settingsActionTitle: String? {
        "Set \(backend.displayName) Folder…"
    }

    public func invalidateExecutableCache() {
        executableCheckedAt = .distantPast
    }

    public func resolvedExecutablePath(forceRefresh: Bool = false) -> String? {
        let now = Date()
        if !forceRefresh, now.timeIntervalSince(executableCheckedAt) < executableCacheTTL {
            return cachedExecutablePath
        }
        let resolved = CLISessionParser.resolveExecutable(named: kind.executableName)
        cachedExecutablePath = resolved
        executableCheckedAt = now
        return resolved
    }

    public func defaultWorkingDirectory() -> String? {
        guard let saved = UserDefaults.standard.string(forKey: defaultWorkingDirectoryKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !saved.isEmpty else {
            return nil
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: saved, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return saved
    }

    public func statusMenuTitle() -> String {
        "Send to \(backend.displayName)"
    }

    public func didSelectInStatusMenu(wasAlreadySelected: Bool) {
        if wasAlreadySelected {
            _ = openSettings()
        }
    }

    @discardableResult
    public func openSettings() -> Bool {
        let panel = NSOpenPanel()
        panel.title = "\(backend.displayName) Working Directory"
        panel.message = "Choose the default folder used when starting a new \(backend.displayName) session. Resumed sessions always use their original project folder."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if let current = defaultWorkingDirectory() {
            panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true)
        }
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else {
            return false
        }
        UserDefaults.standard.set(url.path, forKey: defaultWorkingDirectoryKey)
        return true
    }

    public func composerPlaceholder(hasDirectRPC: Bool) -> String {
        "Ask \(backend.displayName)… (Enter to open in Terminal)"
    }

    public func contextCacheKey() -> String {
        backend.rawValue
    }

    public func connect(forceRefresh: Bool) async throws -> CascadeConnection {
        throw CascadeClient.ClientError.localHubUnavailable
    }

    public func invalidateConnection(ifGeneration generation: UInt64) {}
    public func shutdown() {}
    public func didSendMessage(cascadeId: String, openOrFocus: Bool) {}

    public func listCustomSessions(limit: Int) async throws -> [CascadeSession]? {
        let agentKind = kind
        let entries = await Task.detached(priority: .userInitiated) {
            Self.loadEntries(kind: agentKind, limit: limit)
        }.value

        var map: [String: SessionContext] = [:]
        map.reserveCapacity(entries.count)
        for entry in entries {
            map[entry.session.id] = entry.context
        }
        cachedContexts = map
        contextsLoadedAt = Date()
        return entries.map(\.session)
    }

    public func fetchSessionContexts(sessionIds: [String]) async -> [String: SessionContext]? {
        let now = Date()
        if now.timeIntervalSince(contextsLoadedAt) < contextsCacheTTL, !cachedContexts.isEmpty {
            return filteredContexts(from: cachedContexts, ids: sessionIds)
        }
        let agentKind = kind
        let entries = await Task.detached(priority: .utility) {
            Self.loadEntries(kind: agentKind, limit: max(sessionIds.count, 40))
        }.value

        var map: [String: SessionContext] = [:]
        for entry in entries {
            map[entry.session.id] = entry.context
        }
        cachedContexts = map
        contextsLoadedAt = Date()
        return filteredContexts(from: map, ids: sessionIds)
    }

    public func sendCustomMessage(
        items: [CascadeSendItem],
        target: CascadeSendTarget,
        prompt: String,
        openOrFocus: Bool
    ) async throws -> String? {
        guard let executablePath = resolvedExecutablePath(forceRefresh: true) else {
            throw CLIError.executableNotFound(kind.executableName)
        }

        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !items.isEmpty || !trimmedPrompt.isEmpty else {
            throw CLIError.emptyPayload
        }

        let sessionId: String?
        let workingDirectory: String?
        switch target {
        case .session(let session):
            sessionId = session.id
            workingDirectory = Self.existingDirectory(session.workingDirectory) ?? defaultWorkingDirectory()
        case .newChat, .currentChat:
            sessionId = nil
            workingDirectory = defaultWorkingDirectory()
        }

        let agentKind = kind
        let scriptURL: URL = try await Task.detached(priority: .userInitiated) {
            try Self.prepareLaunchScript(
                kind: agentKind,
                executablePath: executablePath,
                items: items,
                userPrompt: trimmedPrompt,
                sessionId: sessionId,
                workingDirectory: workingDirectory
            )
        }.value

        try await CLITerminalLauncher.open(scriptURL: scriptURL)
        return sessionId ?? ""
    }

    // MARK: - Attachment Materialization & Pruning

    private nonisolated static let attachmentsRoot: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("Snip/cli-attachments", isDirectory: true)
    }()

    public nonisolated static func pruneOldAttachments(maxAge: TimeInterval = 24 * 3600) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: attachmentsRoot,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for url in entries {
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            if mtime < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }

    private nonisolated static func loadEntries(kind: CLIAgentKind, limit: Int) -> [CLISessionEntry] {
        switch kind {
        case .claudeCode:
            return CLISessionParser.loadClaudeSessions(limit: limit)
        case .codex:
            return CLISessionParser.loadCodexSessions(limit: limit)
        }
    }

    private func filteredContexts(
        from map: [String: SessionContext],
        ids: [String]
    ) -> [String: SessionContext] {
        var out: [String: SessionContext] = [:]
        for id in ids {
            if let ctx = map[id] {
                out[id] = ctx
            }
        }
        return out
    }

    private static func existingDirectory(_ path: String?) -> String? {
        guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return trimmed
    }

    private nonisolated static func prepareLaunchScript(
        kind: CLIAgentKind,
        executablePath: String,
        items: [CascadeSendItem],
        userPrompt: String,
        sessionId: String?,
        workingDirectory: String?
    ) throws -> URL {
        let fm = FileManager.default
        let stamp = Date().formatted(.iso8601).replacingOccurrences(of: ":", with: "")
        let runDir = attachmentsRoot.appendingPathComponent(
            "\(stamp)-\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        do {
            try fm.createDirectory(at: runDir, withIntermediateDirectories: true)
        } catch {
            throw CLIError.scriptWriteFailed(error.localizedDescription)
        }

        let totalItems = items.count
        let hasExplicitRef = (1...max(totalItems, 1)).contains { userPrompt.contains("#\($0)") }
        let numbered = totalItems > 1 || hasExplicitRef

        var attachments: [CLIAttachment] = []
        var imagePaths: [URL] = []

        for (offset, item) in items.enumerated() {
            let idx = offset + 1
            switch item {
            case .capture(let ctx):
                var copiedURL: URL?
                if let src = ctx.imagePath, fm.fileExists(atPath: src.path) {
                    let dest = runDir.appendingPathComponent("snip-\(idx).png")
                    do {
                        try fm.copyItem(at: src, to: dest)
                        copiedURL = dest
                        imagePaths.append(dest)
                    } catch {
                        do {
                            let data = try Data(contentsOf: src)
                            try data.write(to: dest, options: .atomic)
                            copiedURL = dest
                            imagePaths.append(dest)
                        } catch {
                            throw CLIError.scriptWriteFailed(error.localizedDescription)
                        }
                    }
                }
                attachments.append(CLIAttachment(
                    index: idx,
                    imagePath: copiedURL,
                    displayName: ctx.headline,
                    captureMarkdown: ctx.markdown(index: numbered ? idx : nil)
                ))

            case .image(let data, let name):
                let dest = runDir.appendingPathComponent("image-\(idx).png")
                do {
                    try data.write(to: dest, options: .atomic)
                } catch {
                    throw CLIError.scriptWriteFailed(error.localizedDescription)
                }
                imagePaths.append(dest)
                attachments.append(CLIAttachment(
                    index: idx,
                    imagePath: dest,
                    displayName: name
                ))

            case .text(let filename, let content):
                let safeName = sanitizeFilename(filename, fallback: "attachment-\(idx).txt")
                let dest = runDir.appendingPathComponent("\(idx)-\(safeName)")
                do {
                    try Data(content.utf8).write(to: dest, options: .atomic)
                } catch {
                    throw CLIError.scriptWriteFailed(error.localizedDescription)
                }
                attachments.append(CLIAttachment(
                    index: idx,
                    textPath: dest,
                    displayName: filename
                ))
            }
        }

        let prompt = CLISessionParser.buildPrompt(
            kind: kind,
            attachments: attachments,
            userPrompt: userPrompt
        )
        let attachmentsDirForCLI = attachments.isEmpty ? nil : runDir
        let argv = CLISessionParser.buildCommand(
            kind: kind,
            executablePath: executablePath,
            attachmentsDirectory: attachmentsDirForCLI,
            imagePaths: imagePaths,
            sessionId: sessionId,
            prompt: prompt
        )
        let scriptText = CLISessionParser.buildLaunchScript(
            workingDirectory: workingDirectory,
            executablePath: executablePath,
            arguments: argv
        )

        let scriptURL = runDir.appendingPathComponent("launch.command")
        do {
            try Data(scriptText.utf8).write(to: scriptURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        } catch {
            throw CLIError.scriptWriteFailed(error.localizedDescription)
        }
        return scriptURL
    }

    private nonisolated static func sanitizeFilename(_ raw: String, fallback: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let cleaned = String(base.map { ch in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "-" || ch == "_")) ? ch : "_"
        }).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(64))
    }
}

/// Opens a generated `.command` launcher script in iTerm2 (when already running)
/// or macOS's default `.command` handler (Terminal.app) with zero AppleScript
/// Automation permission prompts.
@MainActor
private enum CLITerminalLauncher {

    private static let iTermBundleID = "com.googlecode.iterm2"
    private static let terminalBundleID = "com.apple.Terminal"

    static func open(scriptURL: URL) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        if !NSRunningApplication.runningApplications(withBundleIdentifier: iTermBundleID).isEmpty,
           let iTermURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: iTermBundleID) {
            do {
                _ = try await NSWorkspace.shared.open([scriptURL], withApplicationAt: iTermURL, configuration: config)
                return
            } catch {
                // Fall back to default handler below.
            }
        }

        if let handlerURL = NSWorkspace.shared.urlForApplication(toOpen: scriptURL)
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: terminalBundleID) {
            do {
                _ = try await NSWorkspace.shared.open([scriptURL], withApplicationAt: handlerURL, configuration: config)
                return
            } catch {
                throw CLIBackendProvider.CLIError.terminalLaunchFailed(error.localizedDescription)
            }
        }

        if !NSWorkspace.shared.open(scriptURL) {
            throw CLIBackendProvider.CLIError.terminalLaunchFailed("No terminal application registered for .command files.")
        }
    }
}
