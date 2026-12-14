import AppKit
import Carbon.HIToolbox
import SnipCore

/// The selection session:
///   - Hover a window and click to capture that window cleanly (like Claude Code)
///   - Drag anywhere to select a custom region (like macOS Cmd+Shift+4)
///     * Hold Space while dragging to reposition the box
///     * Hold Shift while dragging to lock one axis
///     * Hold Option while dragging to scale symmetrically from the center
///   - Press Space (before dragging) to toggle window hover highlight on/off
///   - Press Return to capture the hovered window (or full display over desktop)
///   - Press Esc or right-click to cancel
///
/// Uses native OverlayWindow AppKit responder events + a local key monitor
/// over a frozen display backdrop, so no CGEventTap or Accessibility grant is needed.
@MainActor
final class OverlayController {

    private struct WindowHit {
        let windowID: CGWindowID
        let frame: CGRect
        let pid: pid_t
        let appName: String?
        let title: String?

        var label: String {
            let name = (appName?.isEmpty == false ? appName : title) ?? "Window"
            return "\(name) · Click to screenshot"
        }
    }

    private enum LockedAxis {
        case x
        case y
    }

    static let shared = OverlayController()

    private var windows: [OverlayWindow] = []
    private var localKeyMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?

    private var active = false
    private var preparing = false
    private var finishing = false
    private var prepareGeneration: UInt64 = 0
    private var finishGeneration: UInt64 = 0
    private var prepareTask: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?
    private(set) var previousApp: NSRunningApplication?

    var isBusy: Bool { active || preparing || finishing }

    private var frozenDisplays: [FrozenDisplay] = []
    private var frozenWindowList: [WindowHit] = []
    private var currentWindowHit: WindowHit?
    private var windowHoverEnabled = true

    // Drag state (all in Quartz global coordinates)
    private var dragOrigin: CGPoint?
    private var dragCurrent: CGPoint?
    private var isDrawing = false
    private var spaceHeld = false
    private var currentModifiers: NSEvent.ModifierFlags = []
    private var shiftLockPoint: CGPoint?
    private var shiftLockedAxis: LockedAxis?

    var onSelection: ((SelectionContext) -> Void)?
    /// Called when selection is cancelled. Parameter is `restoreFocus` (true on
    /// user Esc/right-click, false on app deactivation). Return true if a
    /// suspended composer handled focus restoration itself.
    var onCancel: ((Bool) -> Bool)?
    var onWillCapture: (() -> Void)?

    // MARK: - Lifecycle

    func toggle() {
        isBusy ? cancel() : begin()
    }

    func begin() {
        guard !isBusy, NSApp.modalWindow == nil else { return }

        preparing = true
        capturePreviousAppIfNeeded()

        // Dismiss any existing composer and capture frozen displays + window
        // z-order BEFORE activating Snip so focus-dependent UI stays intact.
        onWillCapture?()
        let snapshotWindows = snapshotWindowHits()

        prepareGeneration &+= 1
        let gen = prepareGeneration
        prepareTask?.cancel()
        prepareTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let capturedDisplays: [FrozenDisplay]
            do {
                capturedDisplays = try await ScreenCapture.captureAllDisplays()
            } catch {
                guard !Task.isCancelled, self.prepareGeneration == gen else { return }
                self.preparing = false
                self.prepareTask = nil
                let openedSettings: Bool
                if !Permissions.screenRecordingGranted() {
                    openedSettings = Notifier.warn(
                        ScreenCaptureError.permissionDenied.localizedDescription,
                        settingsAnchor: "Privacy_ScreenCapture"
                    )
                } else {
                    openedSettings = Notifier.warn("Couldn't capture screen: \(error.localizedDescription)")
                }
                self.finishCancel(restoreFocus: !openedSettings)
                return
            }

            guard !Task.isCancelled, self.prepareGeneration == gen else { return }
            self.preparing = false
            self.prepareTask = nil

            guard !capturedDisplays.isEmpty else {
                let openedSettings: Bool
                if !Permissions.screenRecordingGranted() {
                    openedSettings = Notifier.warn(
                        ScreenCaptureError.permissionDenied.localizedDescription,
                        settingsAnchor: "Privacy_ScreenCapture"
                    )
                } else {
                    openedSettings = Notifier.warn(ScreenCaptureError.noDisplay.localizedDescription)
                }
                self.finishCancel(restoreFocus: !openedSettings)
                return
            }

            // Read cursor AFTER capture finishes so initial highlight never lags.
            let freshCursor = Geo.toQuartz(point: NSEvent.mouseLocation)
            self.presentFrozenOverlay(
                displays: capturedDisplays,
                snapshotWindows: snapshotWindows,
                initialCursor: freshCursor
            )
        }
    }

    private func presentFrozenOverlay(
        displays: [FrozenDisplay],
        snapshotWindows: [WindowHit],
        initialCursor: CGPoint
    ) {
        guard !active else { return }
        if NSApp.modalWindow != nil {
            finishCancel(restoreFocus: false)
            return
        }

        frozenDisplays = displays
        frozenWindowList = snapshotWindows
        windowHoverEnabled = true
        isDrawing = false
        dragOrigin = nil
        dragCurrent = nil
        spaceHeld = false
        currentModifiers = NSEvent.modifierFlags
        shiftLockPoint = nil
        shiftLockedAxis = nil

        let cursorScreen = Geo.screen(containingQuartz: initialCursor)
        let imageByDisplayID = Dictionary(uniqueKeysWithValues: displays.map { ($0.displayID, $0.image) })
        let initialHit = windowHoverEnabled ? snapshotWindows.first { $0.frame.contains(initialCursor) } : nil
        currentWindowHit = initialHit

        windows = NSScreen.screens.map { screen in
            let frozen = ScreenCapture.displayID(for: screen).flatMap { imageByDisplayID[$0] }
            let w = OverlayWindow(screen: screen, frozenImage: frozen)
            w.onEscape = { [weak self] in self?.cancel() }
            w.overlayView.style = .window
            w.overlayView.highlight = initialHit?.frame
            w.overlayView.label = initialHit?.label
            w.overlayView.cursorPoint = initialCursor
            w.overlayView.onMouseMoved = { [weak self] p in self?.handleMouseMoved(at: p) }
            w.overlayView.onMouseDown = { [weak self] p, mods in self?.handleMouseDown(at: p, modifiers: mods) }
            w.overlayView.onMouseDragged = { [weak self] p, mods in self?.handleMouseDragged(at: p, modifiers: mods) }
            w.overlayView.onMouseUp = { [weak self] p in self?.handleMouseUp(at: p) }
            w.overlayView.onRightMouseDown = { [weak self] in self?.cancel() }
            w.display()
            w.orderFrontRegardless()
            return w
        }

        active = true
        installMonitors()

        NSApp.activate(ignoringOtherApps: true)
        if let targetWin = windows.first(where: { $0.screen == cursorScreen }) ?? windows.first {
            targetWin.makeKeyAndOrderFront(nil)
            targetWin.makeFirstResponder(targetWin.overlayView)
        }
        NSCursor.crosshair.set()
    }

    private func installMonitors() {
        removeMonitors()

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            let eventType = event.type
            let keyCode: Int = (eventType == .keyDown || eventType == .keyUp) ? Int(event.keyCode) : -1
            let isRepeat: Bool = (eventType == .keyDown) ? event.isARepeat : false
            let mods = event.modifierFlags
            let shouldConsume = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.active else { return false }
                return self.handleLocalKey(type: eventType, keyCode: keyCode, isRepeat: isRepeat, modifiers: mods)
            }
            return shouldConsume ? nil : event
        }

        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.active else { return }
                // User switched apps (Cmd+Tab, Spotlight, Mission Control) —
                // dismiss the frozen shield cleanly without stealing focus back.
                self.cancel(restoreFocus: false)
            }
        }
    }

    private func removeMonitors() {
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
        if let obs = resignActiveObserver {
            NotificationCenter.default.removeObserver(obs)
            resignActiveObserver = nil
        }
    }

    func cancel(restoreFocus: Bool = true) {
        if preparing {
            prepareGeneration &+= 1
            prepareTask?.cancel()
            prepareTask = nil
            preparing = false
            finishCancel(restoreFocus: restoreFocus)
            return
        }
        if finishing {
            finishGeneration &+= 1
            finishTask?.cancel()
            finishTask = nil
            finishing = false
            finishCancel(restoreFocus: restoreFocus)
            return
        }
        guard active else { return }
        teardown()
        finishCancel(restoreFocus: restoreFocus)
    }

    private func finishCancel(restoreFocus: Bool) {
        let handled = onCancel?(restoreFocus) ?? false
        if restoreFocus {
            if !handled { restorePreviousApp() }
        } else {
            clearPreviousApp()
        }
    }

    func capturePreviousAppIfNeeded() {
        guard previousApp == nil || previousApp?.isTerminated == true else { return }
        previousApp = nil
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }
    }

    func clearPreviousApp() {
        previousApp = nil
    }

    func restorePreviousApp() {
        guard let app = previousApp else { return }
        previousApp = nil
        guard !app.isTerminated else { return }
        NSApp.yieldActivation(to: app)
        app.activate()
    }

    private func teardown() {
        active = false
        preparing = false
        removeMonitors()
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        NSCursor.arrow.set()
        frozenDisplays.removeAll()
        frozenWindowList.removeAll()
        currentWindowHit = nil
        isDrawing = false
        dragOrigin = nil
        dragCurrent = nil
        spaceHeld = false
        shiftLockPoint = nil
        shiftLockedAxis = nil
    }

    // MARK: - Pointer & Keyboard Input

    private func handleMouseMoved(at p: CGPoint) {
        guard active, !isDrawing else { return }
        NSCursor.crosshair.set()
        updateHoverHighlight(at: p)
    }

    private func handleMouseDown(at p: CGPoint, modifiers: NSEvent.ModifierFlags) {
        guard active else { return }
        dragOrigin = p
        dragCurrent = p
        currentModifiers = modifiers
        isDrawing = false
        spaceHeld = false
        shiftLockPoint = modifiers.contains(.shift) ? p : nil
        shiftLockedAxis = nil
    }

    private func handleMouseDragged(at p: CGPoint, modifiers: NSEvent.ModifierFlags) {
        guard active, var origin = dragOrigin else { return }
        let prevShift = currentModifiers.contains(.shift)
        let nowShift = modifiers.contains(.shift)
        currentModifiers = modifiers

        if !isDrawing {
            if hypot(p.x - origin.x, p.y - origin.y) > 4 {
                isDrawing = true
                if nowShift {
                    shiftLockPoint = p
                    shiftLockedAxis = nil
                }
            } else {
                dragCurrent = p
                return
            }
        }

        if spaceHeld, let prev = dragCurrent {
            let dx = p.x - prev.x
            let dy = p.y - prev.y
            origin.x += dx
            origin.y += dy
            dragOrigin = origin
            if var lock = shiftLockPoint {
                lock.x += dx
                lock.y += dy
                shiftLockPoint = lock
            }
        } else {
            if nowShift && !prevShift {
                shiftLockPoint = dragCurrent ?? p
                shiftLockedAxis = nil
            } else if !nowShift && prevShift {
                shiftLockPoint = nil
                shiftLockedAxis = nil
            }
            if nowShift, let lock = shiftLockPoint, shiftLockedAxis == nil {
                let dx = abs(p.x - lock.x)
                let dy = abs(p.y - lock.y)
                if max(dx, dy) > 3 {
                    shiftLockedAxis = (dx >= dy) ? .y : .x
                }
            }
        }

        dragCurrent = p
        repaintDragSelection()
    }

    private func handleMouseUp(at p: CGPoint) {
        guard active else { return }
        if isDrawing {
            if let rect = currentDragRect(), rect.width >= 5, rect.height >= 5 {
                commitRegion(rect)
            } else {
                // User dragged and collapsed back to tiny size — cancel rather
                // than accidentally capturing the whole window behind it.
                cancel()
            }
            return
        }

        // Plain click (no drag): capture the hovered window cleanly (if enabled).
        guard dragOrigin != nil else { return }
        if windowHoverEnabled, let hit = windowHit(at: p) {
            commitWindow(hit)
        } else {
            cancel()
        }
    }

    private func handleLocalKey(
        type: NSEvent.EventType,
        keyCode code: Int,
        isRepeat: Bool,
        modifiers rawMods: NSEvent.ModifierFlags
    ) -> Bool {
        switch type {
        case .keyDown:
            let mods = rawMods.intersection(.deviceIndependentFlagsMask)

            // Esc or Cmd+. cancels cleanly.
            if code == kVK_Escape || (code == kVK_ANSI_Period && mods.contains(.command)) {
                cancel()
                return true
            }

            // Space: hold while dragging to move box; tap when idle to toggle window hover.
            if code == kVK_Space {
                if isDrawing {
                    if !isRepeat { spaceHeld = true }
                } else if !isRepeat {
                    windowHoverEnabled.toggle()
                    let p = Geo.toQuartz(point: NSEvent.mouseLocation)
                    updateHoverHighlight(at: p, force: true)
                }
                return true
            }

            // Return / Enter: commit hovered window (or full display over desktop).
            if code == kVK_Return || code == kVK_ANSI_KeypadEnter {
                if isDrawing, let rect = currentDragRect(), rect.width >= 5, rect.height >= 5 {
                    commitRegion(rect)
                } else {
                    let p = Geo.toQuartz(point: NSEvent.mouseLocation)
                    if windowHoverEnabled, let hit = windowHit(at: p) {
                        commitWindow(hit)
                    } else {
                        commitScreen(at: p)
                    }
                }
                return true
            }

            // Swallow all other keys while overlay is active so AppKit never beeps.
            return true

        case .keyUp:
            if code == kVK_Space {
                spaceHeld = false
            }
            return true

        case .flagsChanged:
            let prevShift = currentModifiers.contains(.shift)
            let nowShift = rawMods.contains(.shift)
            currentModifiers = rawMods
            if isDrawing {
                if nowShift && !prevShift {
                    shiftLockPoint = dragCurrent
                    shiftLockedAxis = nil
                } else if !nowShift && prevShift {
                    shiftLockPoint = nil
                    shiftLockedAxis = nil
                }
                repaintDragSelection()
            }
            return false

        default:
            return false
        }
    }

    // MARK: - Selection Geometry & Painting

    private func currentDragRect() -> CGRect? {
        guard let origin = dragOrigin, let current = dragCurrent else { return nil }
        var effective = current
        if currentModifiers.contains(.shift), let lock = shiftLockPoint {
            switch shiftLockedAxis {
            case .x: effective.x = lock.x
            case .y: effective.y = lock.y
            case .none: break
            }
        }
        if currentModifiers.contains(.option) {
            let rx = abs(effective.x - origin.x)
            let ry = abs(effective.y - origin.y)
            return CGRect(x: origin.x - rx, y: origin.y - ry, width: rx * 2, height: ry * 2)
        }
        return Geo.rect(from: origin, to: effective)
    }

    private func repaintDragSelection() {
        guard let rect = currentDragRect(), let cursor = dragCurrent else { return }
        let label = "\(Int(round(rect.width))) × \(Int(round(rect.height)))"
        for w in windows {
            w.overlayView.style = .drawing
            w.overlayView.highlight = rect
            w.overlayView.label = label
            w.overlayView.cursorPoint = cursor
        }
    }

    private func updateHoverHighlight(at point: CGPoint, force: Bool = false) {
        let hit = windowHoverEnabled ? windowHit(at: point) : nil
        if !force, hit?.windowID == currentWindowHit?.windowID {
            return
        }
        currentWindowHit = hit
        for w in windows {
            w.overlayView.style = .window
            w.overlayView.highlight = hit?.frame
            w.overlayView.label = hit?.label
        }
    }

    // MARK: - Window Hit Testing

    private func snapshotWindowHits() -> [WindowHit] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var hits: [WindowHit] = []
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID != ownPID else { continue }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0 { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 20, bounds.height >= 20 else { continue }
            guard let windowNumber = info[kCGWindowNumber as String] as? CGWindowID else { continue }
            let ownerName = info[kCGWindowOwnerName as String] as? String
            let windowName = info[kCGWindowName as String] as? String
            hits.append(WindowHit(
                windowID: windowNumber,
                frame: bounds,
                pid: ownerPID,
                appName: ownerName,
                title: (windowName?.isEmpty == false) ? windowName : nil
            ))
        }
        return hits
    }

    private func windowHit(at point: CGPoint) -> WindowHit? {
        frozenWindowList.first { $0.frame.contains(point) }
    }

    /// True when another higher-z-order window overlaps `hit`, or when `hit`
    /// is not wholly contained on a single frozen display (e.g. spans displays
    /// or partially off-screen). In either case, ScreenCaptureKit's independent
    /// window capture gives a cleaner image than cropping the flat desktop.
    private func isWindowOccludedOrSplit(
        _ hit: WindowHit,
        in list: [WindowHit],
        displays: [FrozenDisplay]
    ) -> Bool {
        for above in list {
            if above.windowID == hit.windowID { break }
            let overlap = above.frame.intersection(hit.frame)
            if !overlap.isNull && overlap.width > 1 && overlap.height > 1 {
                return true
            }
        }
        let insetFrame = hit.frame.insetBy(dx: 2, dy: 2)
        let whollyOnOneDisplay = displays.contains { $0.frame.contains(insetFrame) }
        return !whollyOnOneDisplay
    }

    // MARK: - Commit

    private func populateWindowMetadata(from hit: WindowHit, into ctx: inout SelectionContext) {
        ctx.pid = hit.pid
        ctx.appName = hit.appName
        ctx.windowTitle = hit.title
        ctx.windowFrame = hit.frame
        if let app = NSRunningApplication(processIdentifier: hit.pid) {
            ctx.appName = ctx.appName ?? app.localizedName
            ctx.bundleID = app.bundleIdentifier
        }
    }

    private func commitWindow(_ hit: WindowHit) {
        var ctx = SelectionContext(kind: .window, rect: hit.frame)
        ctx.windowID = hit.windowID
        populateWindowMetadata(from: hit, into: &ctx)
        let preferIndependent = isWindowOccludedOrSplit(hit, in: frozenWindowList, displays: frozenDisplays)
        finish(ctx, preferIndependentWindow: preferIndependent)
    }

    private func commitRegion(_ rect: CGRect) {
        var ctx = SelectionContext(kind: .region, rect: rect)
        let mid = CGPoint(x: rect.midX, y: rect.midY)
        if let hit = windowHit(at: mid) {
            populateWindowMetadata(from: hit, into: &ctx)
        }
        finish(ctx, preferIndependentWindow: false)
    }

    private func commitScreen(at point: CGPoint) {
        guard let display = frozenDisplays.first(where: { $0.frame.contains(point) }) ?? frozenDisplays.first else {
            cancel()
            return
        }
        let ctx = SelectionContext(kind: .screen, rect: display.frame)
        finish(ctx, preferIndependentWindow: false)
    }

    private func finish(_ ctx: SelectionContext, preferIndependentWindow: Bool) {
        var ctx = ctx
        let rect = ctx.rect
        let windowID = ctx.windowID
        let displays = frozenDisplays
        teardown()

        finishing = true
        finishGeneration &+= 1
        let gen = finishGeneration
        finishTask?.cancel()
        finishTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if preferIndependentWindow, let windowID {
                    ctx.imagePath = try await ScreenCapture.capture(windowID: windowID, fallbackRect: rect)
                } else if !displays.isEmpty {
                    ctx.imagePath = try await ScreenCapture.cropAsync(frozenDisplays: displays, rect: rect)
                } else if let windowID {
                    ctx.imagePath = try await ScreenCapture.capture(windowID: windowID, fallbackRect: rect)
                } else {
                    ctx.imagePath = try await ScreenCapture.capture(rect: rect)
                }
                guard !Task.isCancelled, self.finishGeneration == gen else { return }
                self.finishing = false
                self.finishTask = nil
                ScreenCapture.pruneOldCaptures()
                self.onSelection?(ctx)
            } catch {
                guard !Task.isCancelled, self.finishGeneration == gen else { return }
                self.finishing = false
                self.finishTask = nil
                let anchor = Permissions.screenRecordingGranted() ? nil : "Privacy_ScreenCapture"
                let openedSettings = Notifier.warn(
                    "Couldn't capture screenshot: \(error.localizedDescription)",
                    settingsAnchor: anchor
                )
                self.finishCancel(restoreFocus: !openedSettings)
            }
        }
    }
}

@MainActor
enum Notifier {
    @discardableResult
    static func warn(_ message: String, settingsAnchor: String? = nil) -> Bool {
        if OverlayController.shared.isBusy {
            OverlayController.shared.cancel(restoreFocus: false)
        }
        let alert = NSAlert()
        alert.messageText = "Snip"
        alert.informativeText = message
        alert.alertStyle = .warning
        if let anchor = settingsAnchor {
            alert.addButton(withTitle: "Open Settings…")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
                NSWorkspace.shared.open(url)
                return true
            }
            return false
        }
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        return false
    }
}
