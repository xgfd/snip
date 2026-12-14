import AppKit
import Carbon.HIToolbox
import SnipCore
import SwiftUI
import UniformTypeIdentifiers

/// A panel that can take keyboard focus without yanking the whole app forward,
/// so the thing you selected stays visible and unchanged behind it.
final class ChatPanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

@MainActor
final class ChatPanelController: NSObject, NSWindowDelegate {

    static let shared = ChatPanelController()

    private struct FailedSend {
        let items: [ComposerItem]
        let draft: String
        let errorMessage: String
        let backend: CascadeBackend
        let target: CascadeSendTarget
        let wasManualTarget: Bool
    }

    private var panel: ChatPanel?
    private var model: ComposerModel?
    private var isSuspendedForCapture = false
    private var pendingSendFailure: FailedSend?
    private var localKeyMonitor: Any?
    private var menuBeginObserver: NSObjectProtocol?
    private var menuEndObserver: NSObjectProtocol?
    private var isTrackingMenu = false
    private var focusSelectTask: Task<Void, Never>?
    private var basePanelHeight: CGFloat = 192
    private var lastAutoComposerHeight: CGFloat = ComposerTextView.minHeight
    private var measuredBannerHeight: CGFloat? = nil

    var isPresented: Bool { panel != nil }

    private static let digitKeyCodes: [UInt16: Int] = [
        UInt16(kVK_ANSI_1): 1,
        UInt16(kVK_ANSI_2): 2,
        UInt16(kVK_ANSI_3): 3,
        UInt16(kVK_ANSI_4): 4,
        UInt16(kVK_ANSI_5): 5,
        UInt16(kVK_ANSI_6): 6,
        UInt16(kVK_ANSI_7): 7,
        UInt16(kVK_ANSI_8): 8,
        UInt16(kVK_ANSI_9): 9,
    ]

    /// Entry point from `OverlayController.onSelection`: appends into an
    /// already-open suspended composer, or opens a fresh composer.
    func handleCapturedSelection(_ context: SelectionContext) {
        let deferredError = pendingSendFailure.map { "Previous send failed: \($0.errorMessage)" }
        pendingSendFailure = nil

        if isSuspendedForCapture, let panel, let model {
            isSuspendedForCapture = false
            model.appendCapture(context)
            model.errorBanner = deferredError
            model.focusTick &+= 1
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            startKeyMonitor()
            return
        }
        present(
            items: [ComposerItem(kind: .capture(context), thumbnail: nil)],
            errorBanner: deferredError
        )
    }

    /// Temporarily hides an open composer before taking an additional screenshot
    /// so the panel stays out of the capture while keeping all shots & draft.
    func suspendIfOpenForAdditionalCapture() {
        guard let panel, !isSuspendedForCapture else { return }
        isSuspendedForCapture = true
        stopKeyMonitor()
        panel.orderOut(nil)
    }

    /// Restores the suspended composer (or a deferred send-failure retry panel) if
    /// the user cancels capture. Returns true when this controller handled focus.
    @discardableResult
    func resumeIfSuspendedAfterCancel(activate: Bool) -> Bool {
        if isSuspendedForCapture, let panel, let model {
            isSuspendedForCapture = false
            if let deferred = pendingSendFailure {
                pendingSendFailure = nil
                model.errorBanner = "Previous send failed: \(deferred.errorMessage)"
            }
            if activate {
                model.focusTick &+= 1
                panel.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            } else {
                panel.orderFront(nil)
            }
            startKeyMonitor()
            return activate
        }

        if let deferred = pendingSendFailure {
            pendingSendFailure = nil
            present(
                items: deferred.items,
                initialDraft: deferred.draft,
                errorBanner: deferred.errorMessage,
                initialBackend: deferred.backend,
                initialTarget: deferred.target,
                wasManualTarget: deferred.wasManualTarget,
                activate: activate
            )
            return activate
        }
        return false
    }

    /// Clears deferred retry state and closes any open panel before app exit so
    /// cancelling an active overlay during termination never opens a new window.
    func prepareForTermination() {
        pendingSendFailure = nil
        tearDownPanel()
    }

    /// Surfaces an async send failure without clobbering a newer open composer
    /// or stealing focus behind an active full-screen capture overlay.
    func handleSendFailure(
        items: [ComposerItem],
        draft: String,
        errorMessage: String,
        backend: CascadeBackend,
        target: CascadeSendTarget,
        wasManualTarget: Bool
    ) {
        if OverlayController.shared.isBusy || isSuspendedForCapture {
            pendingSendFailure = FailedSend(
                items: items,
                draft: draft,
                errorMessage: errorMessage,
                backend: backend,
                target: target,
                wasManualTarget: wasManualTarget
            )
            return
        }
        if panel != nil, let activeModel = model {
            activeModel.errorBanner = "Previous send failed: \(errorMessage)"
            return
        }
        present(
            items: items,
            initialDraft: draft,
            errorBanner: errorMessage,
            initialBackend: backend,
            initialTarget: target,
            wasManualTarget: wasManualTarget
        )
    }

    /// Grows or shrinks the floating panel smoothly as the multiline composer
    /// expands up to `ComposerTextView.maxAutoHeight`. Keeps top-left anchored
    /// when room exists below, and expands upward cleanly near the screen bottom.
    func adjustForComposerHeight(_ newHeight: CGFloat) {
        guard let panel else { return }
        let clampedNew = min(max(newHeight, ComposerTextView.minHeight), ComposerTextView.maxAutoHeight)
        guard abs(clampedNew - lastAutoComposerHeight) > 0.5 else { return }

        let oldGrowth = max(0, lastAutoComposerHeight - ComposerTextView.minHeight)
        let newGrowth = max(0, clampedNew - ComposerTextView.minHeight)
        let manualExtra = max(0, panel.frame.size.height - (basePanelHeight + oldGrowth))
        lastAutoComposerHeight = clampedNew

        var frame = panel.frame
        let topY = frame.maxY
        var desiredHeight = basePanelHeight + newGrowth + manualExtra

        if let visible = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            let maxVisibleHeight = max(basePanelHeight, visible.height - 16)
            desiredHeight = min(desiredHeight, maxVisibleHeight)
            frame.size.height = desiredHeight
            frame.origin.y = topY - desiredHeight
            if frame.minY < visible.minY + 8 {
                frame.origin.y = visible.minY + 8
            }
            if frame.maxY > visible.maxY - 8 {
                frame.origin.y = visible.maxY - 8 - frame.size.height
            }
        } else {
            frame.size.height = desiredHeight
            frame.origin.y = topY - desiredHeight
        }
        panel.setFrame(frame, display: true, animate: false)
    }

    /// Expands or shrinks the floating panel smoothly when an error or connection
    /// warning banner appears or clears so the composer never gets squeezed.
    func adjustForBannerHeight(_ newHeight: CGFloat) {
        let clamped = max(0, ceil(newHeight))
        guard let previous = measuredBannerHeight else {
            measuredBannerHeight = clamped
            return
        }
        let delta = clamped - previous
        guard abs(delta) > 0.5, let panel else { return }
        measuredBannerHeight = clamped
        basePanelHeight = max(172, basePanelHeight + delta)

        var frame = panel.frame
        let topY = frame.maxY
        var desiredHeight = max(172, frame.size.height + delta)

        if let visible = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            let maxVisibleHeight = max(basePanelHeight, visible.height - 16)
            desiredHeight = min(desiredHeight, maxVisibleHeight)
            frame.size.height = desiredHeight
            frame.origin.y = topY - desiredHeight
            if frame.minY < visible.minY + 8 {
                frame.origin.y = visible.minY + 8
            }
            if frame.maxY > visible.maxY - 8 {
                frame.origin.y = visible.maxY - 8 - frame.size.height
            }
        } else {
            frame.size.height = desiredHeight
            frame.origin.y = topY - desiredHeight
        }
        panel.setFrame(frame, display: true, animate: false)
    }

    /// Inserts `#<index>` cleanly. If a line for `#<index>` already exists, jumps
    /// the cursor to the end of that line instead of creating a duplicate. In list
    /// mode, inserts `#<index> ` in ascending numeric order; mid-sentence on plain
    /// prose, inserts inline at the cursor.
    func insertImageReference(index: Int) {
        guard let model, index >= 1, index <= model.items.count else { return }
        model.flashHighlight(for: model.items[index - 1].id)

        if let tv = panel?.firstResponder as? NSTextView {
            let fullText = tv.string

            if let existingEnd = DraftRefEditor.endOfExistingLine(for: index, in: fullText) {
                tv.setSelectedRange(NSRange(location: existingEnd, length: 0))
                tv.scrollRangeToVisible(NSRange(location: existingEnd, length: 0))
                return
            }

            let range = tv.selectedRange()
            if let plan = DraftRefEditor.sortedListInsertion(for: index, in: fullText, cursorLocation: range.location) {
                tv.insertText(plan.insertion, replacementRange: NSRange(location: plan.insertOffset, length: 0))
                let clamped = min(plan.cursorOffset, (tv.string as NSString).length)
                tv.setSelectedRange(NSRange(location: clamped, length: 0))
                tv.scrollRangeToVisible(NSRange(location: clamped, length: 0))
                return
            }

            let insertion = DraftRefEditor.inlineInsertion(for: index, in: fullText, range: range)
            tv.insertText(insertion, replacementRange: range)
            tv.scrollRangeToVisible(tv.selectedRange())
            return
        }

        let current = model.draft
        if let existingEnd = DraftRefEditor.endOfExistingLine(for: index, in: current) {
            focusAndSelect(offset: existingEnd)
            return
        }
        let nsCurrent = current as NSString
        if let plan = DraftRefEditor.sortedListInsertion(for: index, in: current, cursorLocation: nsCurrent.length) {
            let mutable = NSMutableString(string: current)
            mutable.insert(plan.insertion, at: plan.insertOffset)
            model.draft = mutable as String
            focusAndSelect(offset: plan.cursorOffset)
            return
        }
        let endRange = NSRange(location: nsCurrent.length, length: 0)
        model.draft = current + DraftRefEditor.inlineInsertion(for: index, in: current, range: endRange)
        focusAndSelect(offset: (model.draft as NSString).length)
    }

    private func focusAndSelect(offset: Int) {
        guard let model else { return }
        focusSelectTask?.cancel()
        model.focusTick &+= 1
        focusSelectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            if let tv = self?.panel?.firstResponder as? NSTextView {
                let clamped = min(max(offset, 0), (tv.string as NSString).length)
                tv.setSelectedRange(NSRange(location: clamped, length: 0))
                tv.scrollRangeToVisible(NSRange(location: clamped, length: 0))
            }
        }
    }

    func present(
        items: [ComposerItem],
        initialDraft: String = "",
        errorBanner: String? = nil,
        initialBackend: CascadeBackend? = nil,
        initialTarget: CascadeSendTarget? = nil,
        wasManualTarget: Bool = false,
        activate: Bool = true
    ) {
        guard !items.isEmpty else { return }
        tearDownPanel()

        let model = ComposerModel(
            items: items,
            draft: initialDraft,
            errorBanner: errorBanner
        )
        self.model = model
        self.lastAutoComposerHeight = ComposerTextView.minHeight
        self.measuredBannerHeight = nil

        let view = ChatView(
            model: model,
            initialBackend: initialBackend,
            initialTarget: initialTarget,
            initialManualTarget: wasManualTarget,
            onAddSnip: {
                OverlayController.shared.begin()
            },
            onInsertRef: { [weak self] index in
                self?.insertImageReference(index: index)
            },
            onComposerHeightChange: { [weak self] h in
                self?.adjustForComposerHeight(h)
            },
            onBannerHeightChange: { [weak self] h in
                self?.adjustForBannerHeight(h)
            },
            onClose: { [weak self] restoreFocus in
                self?.close(restoreFocus: restoreFocus)
            }
        )

        let panel = ChatPanel(
            contentRect: NSRect(x: 0, y: 0, width: 430, height: 192),
            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        panel.onEscape = { [weak self] in self?.close(restoreFocus: true) }
        if let closeBtn = panel.standardWindowButton(.closeButton) {
            closeBtn.target = self
            closeBtn.action = #selector(closeButtonClicked)
        }
        let hostingView = NSHostingView(rootView: view)
        panel.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        let naturalHeight = max(172, ceil(hostingView.fittingSize.height))
        self.basePanelHeight = naturalHeight
        panel.setContentSize(NSSize(width: 430, height: naturalHeight))
        if let firstCtx = items.compactMap(\.captureContext).first {
            panel.setFrameTopLeftPoint(anchor(for: firstCtx, panelSize: panel.frame.size))
        } else {
            let cursor = Geo.toQuartz(point: NSEvent.mouseLocation)
            let fallback = SelectionContext(kind: .region, rect: CGRect(origin: cursor, size: CGSize(width: 1, height: 1)))
            panel.setFrameTopLeftPoint(anchor(for: fallback, panelSize: panel.frame.size))
        }

        if activate {
            OverlayController.shared.capturePreviousAppIfNeeded()
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            model.focusTick &+= 1
        } else {
            panel.orderFront(nil)
        }
        self.panel = panel
        startKeyMonitor()
    }

    @objc private func closeButtonClicked() {
        close(restoreFocus: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        close(restoreFocus: true)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        if panel != nil {
            close(restoreFocus: true)
        }
    }

    private func stopKeyMonitor() {
        if let m = localKeyMonitor { NSEvent.removeMonitor(m) }
        localKeyMonitor = nil
        if let obs = menuBeginObserver { NotificationCenter.default.removeObserver(obs) }
        menuBeginObserver = nil
        if let obs = menuEndObserver { NotificationCenter.default.removeObserver(obs) }
        menuEndObserver = nil
        isTrackingMenu = false
    }

    private func tearDownPanel() {
        stopKeyMonitor()
        focusSelectTask?.cancel()
        focusSelectTask = nil
        isSuspendedForCapture = false
        lastAutoComposerHeight = ComposerTextView.minHeight
        measuredBannerHeight = nil
        let closingPanel = panel
        panel = nil
        model = nil
        closingPanel?.delegate = nil
        // Detach contentView and close synchronously so SwiftUI `.onDisappear`
        // always runs immediately to cancel tasks and stop Dictation mic capture.
        closingPanel?.contentView = nil
        closingPanel?.close()
    }

    func close(restoreFocus: Bool = false) {
        let hadPanel = (panel != nil)
        tearDownPanel()
        if hadPanel {
            if restoreFocus {
                OverlayController.shared.restorePreviousApp()
            } else {
                OverlayController.shared.clearPreviousApp()
            }
        }
    }

    /// Pastes image(s) from the system clipboard straight into the unified
    /// strip (supporting ⌃⇧⌘4 screenshots, browser Copy Image, Preview/Figma
    /// copies, and image files copied in Finder). Returns true immediately when
    /// image content is detected so `⌘V` doesn't also paste a URL or beep, while
    /// performing file I/O and PNG transcoding off the main thread.
    @discardableResult
    func pasteImagesFromClipboard() -> Bool {
        guard let targetModel = model else { return false }
        let pb = NSPasteboard.general

        // 1. Copied Finder file URLs: attach image files directly and never
        //    mistakenly grab Finder's generic file-icon TIFF.
        if let urls = pb.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            let imageURLs = urls.filter { url in
                !url.hasDirectoryPath
                    && (UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false)
            }
            guard !imageURLs.isEmpty else { return false }
            Task { @MainActor [weak self, weak targetModel] in
                let encoded: [(Data, String, CGImage?)] = await Task.detached(priority: .userInitiated) {
                    var results: [(Data, String, CGImage?)] = []
                    for url in imageURLs {
                        if let png = ImageEncoding.readFileAsPNG(at: url) {
                            let thumb = ImageEncoding.makeThumbnailCGImage(from: png)
                            results.append((png, url.lastPathComponent, thumb))
                        }
                    }
                    return results
                }.value
                guard let self, let targetModel, self.model === targetModel else { return }
                for (png, name, thumbCG) in encoded {
                    let thumb = thumbCG.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                        ?? NSImage(data: png)
                    targetModel.appendImage(png, name: name, thumbnail: thumb)
                }
            }
            return true
        }

        // 2. If clipboard carries non-URL plain text alongside an image preview
        //    (e.g. spreadsheet cells), let normal text paste handle it.
        if let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty,
           !Self.looksLikeSingleURL(text) {
            return false
        }

        // 3. Raw clipboard image (⌃⇧⌘4, Copy Image in Chrome/Safari/Preview/etc.).
        if let png = pb.data(forType: .png), ImageEncoding.hasPNGSignature(png) {
            Task { @MainActor [weak self, weak targetModel] in
                let thumbCG = await Task.detached(priority: .userInitiated) {
                    ImageEncoding.makeThumbnailCGImage(from: png)
                }.value
                guard let self, let targetModel, self.model === targetModel else { return }
                let thumb = thumbCG.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                    ?? NSImage(data: png)
                targetModel.appendImage(png, name: "Pasted image", thumbnail: thumb)
            }
            return true
        }
        if let rawData = pb.data(forType: NSPasteboard.PasteboardType("public.jpeg"))
            ?? pb.data(forType: .tiff) {
            transcodeAndAppendClipboardImage(rawData, to: targetModel)
            return true
        }
        if let image = NSImage(pasteboard: pb), let tiff = image.tiffRepresentation {
            transcodeAndAppendClipboardImage(tiff, to: targetModel)
            return true
        }
        return false
    }

    private func transcodeAndAppendClipboardImage(_ rawData: Data, to targetModel: ComposerModel) {
        Task { @MainActor [weak self, weak targetModel] in
            let decoded: (Data, CGImage?)? = await Task.detached(priority: .userInitiated) {
                guard let png = ImageEncoding.transcodeToPNG(rawData) else { return nil }
                return (png, ImageEncoding.makeThumbnailCGImage(from: png))
            }.value
            guard let self, let targetModel, self.model === targetModel,
                  let (png, thumbCG) = decoded else { return }
            let thumb = thumbCG.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                ?? NSImage(data: png)
            targetModel.appendImage(png, name: "Pasted image", thumbnail: thumb)
        }
    }

    private static func looksLikeSingleURL(_ s: String) -> Bool {
        guard !s.contains(where: \.isWhitespace) else { return false }
        let lower = s.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    private static let shortcutModifierMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    /// Handles Escape to dismiss, `⌘V` image paste, and `⌘1`–`⌘9` to insert
    /// `#1`–`#9` references straight at the cursor.
    private func startKeyMonitor() {
        stopKeyMonitor()
        menuBeginObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.isTrackingMenu = true }
        }
        menuEndObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.isTrackingMenu = false }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            let keyCode = event.keyCode
            let mods = event.modifierFlags.intersection(Self.shortcutModifierMask)
            let shouldConsume = MainActor.assumeIsolated { () -> Bool in
                guard let self, let panel = self.panel, panel.isKeyWindow else { return false }
                if self.hasAuxiliaryWindowOpen { return false }
                if keyCode == UInt16(kVK_Escape) {
                    // Let active IME composition (e.g. Chinese/Japanese input) consume Escape first.
                    if let tv = panel.firstResponder as? NSTextView, tv.hasMarkedText() {
                        return false
                    }
                    self.close(restoreFocus: true)
                    return true
                }
                if mods == [.command], keyCode == UInt16(kVK_ANSI_V) {
                    return self.pasteImagesFromClipboard()
                }
                if mods == [.command], keyCode == UInt16(kVK_ANSI_N) {
                    self.model?.newChatRequestTick &+= 1
                    return true
                }
                if mods == [.command], let idx = Self.digitKeyCodes[keyCode] {
                    guard let model = self.model, idx <= model.items.count else { return false }
                    self.insertImageReference(index: idx)
                    return true
                }
                return false
            }
            return shouldConsume ? nil : event
        }
    }

    private var hasAuxiliaryWindowOpen: Bool {
        if isTrackingMenu || NSApp.modalWindow != nil { return true }
        return NSApp.windows.contains { w in
            guard w.isVisible, w !== panel, !w.ignoresMouseEvents else { return false }
            return w.level == .popUpMenu
        }
    }

    /// Sit just under the selection, nudged cleanly inside screen visible bounds.
    private func anchor(for context: SelectionContext, panelSize: NSSize) -> NSPoint {
        let sel = Geo.toCocoa(context.rect)
        let screen = Geo.screen(containingQuartz: CGPoint(x: context.rect.midX, y: context.rect.midY))
            ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x = sel.minX
        var topY = sel.minY - 12

        if topY - panelSize.height < visible.minY {
            topY = sel.maxY + 12 + panelSize.height
        }
        topY = min(max(topY, visible.minY + panelSize.height + 8), visible.maxY - 8)
        x = min(max(x, visible.minX + 8), visible.maxX - panelSize.width - 8)
        return NSPoint(x: x, y: topY)
    }
}
