import AppKit
import Carbon.HIToolbox
import CoreGraphics
import SnipCore
import SQLite3

/// Sends captured screenshots (and optional prompt text) into the Antigravity
/// Desktop app (`/Applications/Antigravity.app`), supporting the active
/// conversation, a brand-new conversation (`⌘N`), or any recent conversation
/// (switched via Antigravity's `⌘K` conversation palette).
@MainActor
enum AntigravityApp {

    struct ConversationTarget: Identifiable, Hashable, Sendable {
        let id: String
        let title: String
    }

    enum SendTarget: Hashable, Sendable {
        case currentChat
        case newChat
        case conversation(ConversationTarget)
    }

    static let bundleID = "com.google.antigravity"
    static let appURL = URL(fileURLWithPath: "/Applications/Antigravity.app")

    static func activeWindowTitle() -> String? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
            return nil
        }
        let targetPID = app.processIdentifier
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == targetPID else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 200, bounds.height >= 200 else { continue }
            if let title = info[kCGWindowName as String] as? String, !title.isEmpty {
                return title
            }
        }
        return nil
    }

    /// Reads recent top-level conversations from Antigravity's local summary index
    /// off the main thread so SQLite busy-timeout never stalls the UI.
    static func listRecentConversationsAsync(limit: Int = 20) async -> [ConversationTarget] {
        await Task.detached(priority: .userInitiated) {
            listRecentConversationsSync(limit: limit)
        }.value
    }

    private nonisolated static func listRecentConversationsSync(limit: Int) -> [ConversationTarget] {
        let dbPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/conversation_summaries.db").path
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }

        let rows = queryConversations(path: dbPath, flags: SQLITE_OPEN_READONLY, limit: limit)
        if !rows.isEmpty { return rows }

        // Fallback for WAL lock contention: open immutable read-only URI.
        let uri = "file:\(dbPath)?mode=ro&immutable=1"
        return queryConversations(path: uri, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, limit: limit)
    }

    private nonisolated static func queryConversations(path: String, flags: Int32, limit: Int) -> [ConversationTarget] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)

        let sql = """
        SELECT conversation_id, title
        FROM conversation_summaries
        WHERE parent_conversation_id = '' AND killed = 0 AND title != ''
        ORDER BY last_modified_time DESC
        LIMIT ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        var results: [ConversationTarget] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idPtr = sqlite3_column_text(stmt, 0),
                  let titlePtr = sqlite3_column_text(stmt, 1) else { continue }
            let id = String(cString: idPtr)
            let title = String(cString: titlePtr).trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty {
                results.append(ConversationTarget(id: id, title: title))
            }
        }
        return results
    }

    enum SendError: LocalizedError {
        case accessibilityDenied
        case appNotFound
        case launchFailed(String)

        var errorDescription: String? {
            switch self {
            case .accessibilityDenied:
                return "Legacy Antigravity paste fallback needs Accessibility permission (start Antigravity Hub to send via direct RPC without Accessibility)."
            case .appNotFound:
                return "Antigravity.app was not found in /Applications."
            case .launchFailed(let detail):
                return "Could not launch Antigravity.app: \(detail)"
            }
        }
    }

    static func send(
        items: [CascadeSendItem],
        target: SendTarget,
        prompt: String,
        autoSubmit: Bool = true
    ) async throws {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !items.isEmpty || !trimmedPrompt.isEmpty else { return }

        if !Permissions.accessibilityTrusted(prompting: true) {
            let err = SendError.accessibilityDenied
            Notifier.warn(
                err.localizedDescription,
                settingsAnchor: "Privacy_Accessibility"
            )
            throw err
        }

        let (imageDatas, finalPrompt) = await Task.detached(priority: .userInitiated) {
            var images: [Data] = []
            var textBlocks: [String] = []
            for item in items {
                switch item {
                case .capture(let context):
                    if let path = context.imagePath, let png = try? Data(contentsOf: path) {
                        images.append(png)
                    }
                case .image(let data, _):
                    images.append(data)
                case .text(let filename, let content):
                    textBlocks.append("`\(filename)`:\n```\n\(content)\n```")
                }
            }
            var combinedTextParts: [String] = []
            if !textBlocks.isEmpty { combinedTextParts.append(textBlocks.joined(separator: "\n\n")) }
            if !trimmedPrompt.isEmpty { combinedTextParts.append(trimmedPrompt) }
            return (images, combinedTextParts.joined(separator: "\n\n"))
        }.value

        guard !imageDatas.isEmpty || !finalPrompt.isEmpty else { return }

        try await activateAntigravity()

        let expectedBundleIDs = [bundleID]
        let displayName = "Antigravity"
        let pb = NSPasteboard.general
        let savedClipboard = DesktopAppSender.PasteboardSnapshot.capture(from: pb)
        var lastWrittenChangeCount: Int?
        var completedPaste = false
        defer {
            if let expectedCount = lastWrittenChangeCount {
                if completedPaste {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        savedClipboard.restore(to: .general, onlyIfChangeCount: expectedCount)
                    }
                } else {
                    savedClipboard.restore(to: .general, onlyIfChangeCount: expectedCount)
                }
            }
        }

        switch target {
        case .currentChat:
            break

        case .newChat:
            try DesktopAppSender.ensureFrontmost(expectedBundleIDs: expectedBundleIDs, displayName: displayName)
            postKey(CGKeyCode(kVK_ANSI_N), flags: .maskCommand)
            try? await Task.sleep(for: .milliseconds(380))

        case .conversation(let conv):
            // Skip switching if Antigravity is already displaying this conversation.
            let activeTitle = activeWindowTitle() ?? ""
            let alreadyOpen = !activeTitle.isEmpty && (
                conv.title.hasPrefix(activeTitle.replacingOccurrences(of: "...", with: ""))
                || activeTitle.hasPrefix(conv.title)
            )
            if !alreadyOpen {
                // Use Antigravity's Cmd+K Conversations palette to open the chosen conversation.
                try DesktopAppSender.ensureFrontmost(expectedBundleIDs: expectedBundleIDs, displayName: displayName)
                postKey(CGKeyCode(kVK_ANSI_K), flags: .maskCommand)
                try? await Task.sleep(for: .milliseconds(260))

                try DesktopAppSender.ensureFrontmost(expectedBundleIDs: expectedBundleIDs, displayName: displayName)
                pb.clearContents()
                pb.setString(conv.title, forType: .string)
                lastWrittenChangeCount = pb.changeCount
                postKey(CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
                try? await Task.sleep(for: .milliseconds(320))

                try DesktopAppSender.ensureFrontmost(expectedBundleIDs: expectedBundleIDs, displayName: displayName)
                postKey(CGKeyCode(kVK_Return), flags: [])
                try? await Task.sleep(for: .milliseconds(450))
            }
        }

        for (idx, png) in imageDatas.enumerated() {
            try DesktopAppSender.ensureFrontmost(expectedBundleIDs: expectedBundleIDs, displayName: displayName)
            pb.clearContents()
            pb.setData(png, forType: .png)
            lastWrittenChangeCount = pb.changeCount
            postKey(CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
            if idx < imageDatas.count - 1 || !finalPrompt.isEmpty || autoSubmit {
                try? await Task.sleep(for: .milliseconds(220))
            }
        }

        if !finalPrompt.isEmpty {
            try DesktopAppSender.ensureFrontmost(expectedBundleIDs: expectedBundleIDs, displayName: displayName)
            pb.clearContents()
            pb.setString(finalPrompt, forType: .string)
            lastWrittenChangeCount = pb.changeCount
            postKey(CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
            if autoSubmit {
                try? await Task.sleep(for: .milliseconds(150))
                try DesktopAppSender.ensureFrontmost(expectedBundleIDs: expectedBundleIDs, displayName: displayName)
                postKey(CGKeyCode(kVK_Return), flags: [])
            }
        } else if autoSubmit && !imageDatas.isEmpty {
            try? await Task.sleep(for: .milliseconds(200))
            try DesktopAppSender.ensureFrontmost(expectedBundleIDs: expectedBundleIDs, displayName: displayName)
            postKey(CGKeyCode(kVK_Return), flags: [])
        }
        completedPaste = true
    }

    private static func activateAntigravity() async throws {
        let expectedBundleIDs = [bundleID]
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            app.activate(options: [.activateAllWindows])
            try await DesktopAppSender.waitUntilFrontmost(
                expectedBundleIDs: expectedBundleIDs,
                displayName: "Antigravity",
                timeoutMs: 1500
            )
            return
        }

        guard FileManager.default.fileExists(atPath: appURL.path) else {
            let err = SendError.appNotFound
            Notifier.warn(err.localizedDescription)
            throw err
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            try await DesktopAppSender.waitUntilFrontmost(
                expectedBundleIDs: expectedBundleIDs,
                displayName: "Antigravity",
                timeoutMs: 4000
            )
            try? await Task.sleep(for: .milliseconds(600))
            try DesktopAppSender.ensureFrontmost(expectedBundleIDs: expectedBundleIDs, displayName: "Antigravity")
        } catch let focusErr as DesktopAppSender.SendError {
            throw focusErr
        } catch {
            let err = SendError.launchFailed(error.localizedDescription)
            Notifier.warn(err.localizedDescription)
            throw err
        }
    }

    private static func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
