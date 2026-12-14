import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import SnipCore

/// Describes a native macOS AI desktop app that Snip can drive via
/// Accessibility + clipboard paste (e.g. Claude, ChatGPT, Codex).
public struct DesktopAppSpec: Sendable, Hashable {
    public let displayName: String
    public let bundleIDs: [String]
    public let fallbackAppNames: [String]

    public init(displayName: String, bundleIDs: [String], fallbackAppNames: [String]) {
        self.displayName = displayName
        self.bundleIDs = bundleIDs
        self.fallbackAppNames = fallbackAppNames
    }
}

/// Discovers, activates, and pastes captured screenshots + prompt into macOS
/// desktop AI apps (Claude.app, ChatGPT.app, Codex.app).
@MainActor
enum DesktopAppSender {

    static func resolveAppURL(for spec: DesktopAppSpec) -> URL? {
        for bundleID in spec.bundleIDs {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
               FileManager.default.fileExists(atPath: url.path) {
                return url.standardizedFileURL
            }
        }

        let homeApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
        let searchRoots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            homeApps,
        ]
        for root in searchRoots {
            for name in spec.fallbackAppNames {
                let candidate = root.appendingPathComponent("\(name).app", isDirectory: true)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate.standardizedFileURL
                }
            }
        }
        return nil
    }

    static func isInstalled(_ spec: DesktopAppSpec) -> Bool {
        resolveAppURL(for: spec) != nil
    }

    static func isRunning(_ spec: DesktopAppSpec) -> Bool {
        spec.bundleIDs.contains { bundleID in
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .contains { !$0.isTerminated }
        }
    }

    static func activeWindowTitle(for spec: DesktopAppSpec) -> String? {
        let running = spec.bundleIDs.compactMap {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0).first
        }.first
        guard let app = running else { return nil }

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
            if let title = info[kCGWindowName as String] as? String {
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, trimmed.caseInsensitiveCompare(spec.displayName) != .orderedSame {
                    return trimmed
                }
            }
        }
        return nil
    }

    enum SendError: LocalizedError {
        case accessibilityDenied(String)
        case appNotFound(String)
        case launchFailed(String, String)
        case focusLost(String)

        var errorDescription: String? {
            switch self {
            case .accessibilityDenied(let app):
                return "Sending to \(app) needs Accessibility permission in System Settings."
            case .appNotFound(let app):
                return "\(app).app was not found on this Mac."
            case .launchFailed(let app, let detail):
                return "Could not launch \(app): \(detail)"
            case .focusLost(let app):
                return "\(app) was not frontmost, so Snip cancelled paste to avoid sending into another window."
            }
        }
    }

    nonisolated static func isTargetFrontmost(
        frontmostBundleID: String?,
        expectedBundleIDs: [String]
    ) -> Bool {
        guard let active = frontmostBundleID, !active.isEmpty else { return false }
        return expectedBundleIDs.contains { $0.caseInsensitiveCompare(active) == .orderedSame }
    }

    static func waitUntilFrontmost(
        expectedBundleIDs: [String],
        displayName: String,
        timeoutMs: Int
    ) async throws {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            if isTargetFrontmost(
                frontmostBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                expectedBundleIDs: expectedBundleIDs
            ) {
                try? await Task.sleep(for: .milliseconds(120))
                try ensureFrontmost(expectedBundleIDs: expectedBundleIDs, displayName: displayName)
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        try ensureFrontmost(expectedBundleIDs: expectedBundleIDs, displayName: displayName)
    }

    static func ensureFrontmost(expectedBundleIDs: [String], displayName: String) throws {
        let active = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard isTargetFrontmost(frontmostBundleID: active, expectedBundleIDs: expectedBundleIDs) else {
            let err = SendError.focusLost(displayName)
            Notifier.warn(err.localizedDescription)
            throw err
        }
    }

    struct PasteboardSnapshot: Sendable {
        private let items: [[String: Data]]

        @MainActor
        static func capture(from pb: NSPasteboard = .general) -> PasteboardSnapshot {
            let captured: [[String: Data]] = (pb.pasteboardItems ?? []).compactMap { item in
                var entry: [String: Data] = [:]
                for type in item.types {
                    if let data = item.data(forType: type) {
                        entry[type.rawValue] = data
                    }
                }
                return entry.isEmpty ? nil : entry
            }
            return PasteboardSnapshot(items: captured)
        }

        @MainActor
        func restore(to pb: NSPasteboard = .general, onlyIfChangeCount expectedChangeCount: Int) {
            guard pb.changeCount == expectedChangeCount else { return }
            pb.clearContents()
            guard !items.isEmpty else { return }
            let restoredItems = items.map { entry -> NSPasteboardItem in
                let pbItem = NSPasteboardItem()
                for (rawType, data) in entry {
                    pbItem.setData(data, forType: NSPasteboard.PasteboardType(rawType))
                }
                return pbItem
            }
            pb.writeObjects(restoredItems)
        }
    }

    static func send(
        spec: DesktopAppSpec,
        items: [CascadeSendItem],
        target: CascadeSendTarget,
        prompt: String,
        autoSubmit: Bool = true
    ) async throws {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !items.isEmpty || !trimmedPrompt.isEmpty else { return }

        if !Permissions.accessibilityTrusted(prompting: true) {
            let err = SendError.accessibilityDenied(spec.displayName)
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

        try await activateApp(spec: spec)

        let pb = NSPasteboard.general
        let savedClipboard = PasteboardSnapshot.capture(from: pb)
        var lastWrittenChangeCount: Int?
        var completedPaste = false
        defer {
            if let expectedCount = lastWrittenChangeCount {
                if completedPaste {
                    Task { @MainActor in
                        // Give the target app time to finish reading the final Cmd+V
                        // before restoring the user's previous clipboard.
                        try? await Task.sleep(for: .milliseconds(250))
                        savedClipboard.restore(to: .general, onlyIfChangeCount: expectedCount)
                    }
                } else {
                    savedClipboard.restore(to: .general, onlyIfChangeCount: expectedCount)
                }
            }
        }

        if case .newChat = target {
            try ensureFrontmost(expectedBundleIDs: spec.bundleIDs, displayName: spec.displayName)
            postKey(CGKeyCode(kVK_ANSI_N), flags: .maskCommand)
            try? await Task.sleep(for: .milliseconds(380))
        }

        for (idx, png) in imageDatas.enumerated() {
            try ensureFrontmost(expectedBundleIDs: spec.bundleIDs, displayName: spec.displayName)
            pb.clearContents()
            pb.setData(png, forType: .png)
            lastWrittenChangeCount = pb.changeCount
            postKey(CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
            let hasMore = idx < imageDatas.count - 1 || !finalPrompt.isEmpty || autoSubmit
            if hasMore {
                try? await Task.sleep(for: .milliseconds(260))
            }
        }

        if !finalPrompt.isEmpty {
            try ensureFrontmost(expectedBundleIDs: spec.bundleIDs, displayName: spec.displayName)
            pb.clearContents()
            pb.setString(finalPrompt, forType: .string)
            lastWrittenChangeCount = pb.changeCount
            postKey(CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
            if autoSubmit {
                try? await Task.sleep(for: .milliseconds(180))
                try ensureFrontmost(expectedBundleIDs: spec.bundleIDs, displayName: spec.displayName)
                postKey(CGKeyCode(kVK_Return), flags: [])
            }
        } else if autoSubmit && !imageDatas.isEmpty {
            try? await Task.sleep(for: .milliseconds(200))
            try ensureFrontmost(expectedBundleIDs: spec.bundleIDs, displayName: spec.displayName)
            postKey(CGKeyCode(kVK_Return), flags: [])
        }
        completedPaste = true
    }

    private static func activateApp(spec: DesktopAppSpec) async throws {
        for bundleID in spec.bundleIDs {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                app.activate(options: [.activateAllWindows])
                try await waitUntilFrontmost(
                    expectedBundleIDs: spec.bundleIDs,
                    displayName: spec.displayName,
                    timeoutMs: 1500
                )
                return
            }
        }

        guard let appURL = resolveAppURL(for: spec) else {
            let err = SendError.appNotFound(spec.displayName)
            Notifier.warn(err.localizedDescription)
            throw err
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            try await waitUntilFrontmost(
                expectedBundleIDs: spec.bundleIDs,
                displayName: spec.displayName,
                timeoutMs: 4000
            )
            // Allow cold-launched Electron/WebView windows extra time to focus their input.
            try? await Task.sleep(for: .milliseconds(800))
            try ensureFrontmost(expectedBundleIDs: spec.bundleIDs, displayName: spec.displayName)
        } catch let sendErr as SendError {
            throw sendErr
        } catch {
            let err = SendError.launchFailed(spec.displayName, error.localizedDescription)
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
