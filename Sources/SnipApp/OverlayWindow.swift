import AppKit
import Carbon.HIToolbox
import SnipCore

/// Borderless, shielding-level window covering one display.
///
/// The frozen display snapshot sits in its own GPU-cached `CALayer` so moving
/// the cursor or dragging a selection never re-blits the full 5K bitmap.
final class OverlayWindow: NSWindow {

    let overlayView = OverlayView()
    private let backdropView = NSView()

    var onEscape: (() -> Void)?

    init(screen: NSScreen, frozenImage: CGImage? = nil) {
        let localBounds = NSRect(origin: .zero, size: screen.frame.size)
        super.init(contentRect: screen.frame,
                   styleMask: .borderless,
                   backing: .buffered,
                   defer: false)
        isOpaque = (frozenImage != nil)
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        if let cs = screen.colorSpace {
            colorSpace = cs
        }
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let root = NSView(frame: localBounds)
        root.wantsLayer = true
        root.autoresizingMask = [.width, .height]

        backdropView.frame = localBounds
        backdropView.autoresizingMask = [.width, .height]
        let backingLayer = CALayer()
        backingLayer.actions = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "opacity": NSNull()
        ]
        backingLayer.contentsGravity = .resize
        backingLayer.contentsScale = screen.backingScaleFactor
        backingLayer.contents = frozenImage
        // Assign layer BEFORE wantsLayer = true so AppKit treats backdropView
        // as layer-hosting and never overwrites backingLayer.contents on display.
        backdropView.layer = backingLayer
        backdropView.wantsLayer = true

        overlayView.frame = localBounds
        overlayView.autoresizingMask = [.width, .height]
        overlayView.setAccessibilityElement(false)

        root.addSubview(backdropView)
        root.addSubview(overlayView)
        contentView = root
        setFrame(screen.frame, display: false)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        // Handled by OverlayController's local key monitor; swallow here so
        // AppKit never emits a system beep.
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == UInt16(kVK_Escape) {
            onEscape?()
            return true
        }
        return true
    }
}

final class OverlayView: NSView {

    enum HighlightStyle {
        case window
        case drawing
    }

    /// Highlight / selection rect in Quartz (global, top-left origin) space, or nil.
    var highlight: CGRect? {
        didSet {
            if oldValue != highlight { needsDisplay = true }
        }
    }
    var label: String? {
        didSet {
            if oldValue != label { needsDisplay = true }
        }
    }
    var style: HighlightStyle = .window {
        didSet {
            if oldValue != style { needsDisplay = true }
        }
    }
    /// Cursor location in Quartz space — only triggers redraw while dragging
    /// (to update the macOS-style live W×H badge beside the cursor).
    var cursorPoint: CGPoint? {
        didSet {
            if style == .drawing, oldValue != cursorPoint {
                needsDisplay = true
            }
        }
    }

    var onMouseMoved: ((CGPoint) -> Void)?
    var onMouseDown: ((CGPoint, NSEvent.ModifierFlags) -> Void)?
    var onMouseDragged: ((CGPoint, NSEvent.ModifierFlags) -> Void)?
    var onMouseUp: ((CGPoint) -> Void)?
    var onRightMouseDown: (() -> Void)?

    private var trackingArea: NSTrackingArea?

    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.crosshair.set()
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.crosshair.set()
        onMouseMoved?(Geo.toQuartz(point: NSEvent.mouseLocation))
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?(Geo.toQuartz(point: NSEvent.mouseLocation))
    }

    override func mouseDown(with event: NSEvent) {
        onMouseDown?(Geo.toQuartz(point: NSEvent.mouseLocation), event.modifierFlags)
    }

    override func mouseDragged(with event: NSEvent) {
        onMouseDragged?(Geo.toQuartz(point: NSEvent.mouseLocation), event.modifierFlags)
    }

    override func mouseUp(with event: NSEvent) {
        onMouseUp?(Geo.toQuartz(point: NSEvent.mouseLocation))
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightMouseDown?()
    }

    override func scrollWheel(with event: NSEvent) {
        // Absorb scroll while selecting so underlying apps never scroll.
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let win = window else { return }

        switch style {
        case .window:
            drawWindowHover(in: win)
        case .drawing:
            drawRegionSelection(in: win)
        }
    }

    /// Subtle native macOS-style blue tint on the hovered window, with NO
    /// full-screen dimming so the desktop stays crisp and legible.
    private func drawWindowHover(in win: NSWindow) {
        guard let q = highlight, q.width > 1, q.height > 1 else { return }
        let global = Geo.toCocoa(q)
        guard global.intersects(win.frame) else { return }

        let local = NSRect(x: global.minX - win.frame.minX,
                           y: global.minY - win.frame.minY,
                           width: global.width,
                           height: global.height)

        let radius: CGFloat = 10
        let fillPath = NSBezierPath(roundedRect: local, xRadius: radius, yRadius: radius)
        NSColor.systemBlue.withAlphaComponent(0.08).setFill()
        fillPath.fill()

        let strokePath = NSBezierPath(roundedRect: local.insetBy(dx: 0.75, dy: 0.75), xRadius: radius, yRadius: radius)
        strokePath.lineWidth = 1.5
        NSColor.systemBlue.withAlphaComponent(0.55).setStroke()
        strokePath.stroke()

        if let label, !label.isEmpty {
            drawWindowPill(label, for: local)
        }
    }

    /// Native macOS `Cmd+Shift+4` drag selection: subtle scrim outside the box,
    /// completely untinted interior, crisp 1px outer dark + 1px inner white
    /// hairline border, and compact W×H badge beside the crosshair.
    private func drawRegionSelection(in win: NSWindow) {
        guard let q = highlight, q.width > 1, q.height > 1 else {
            NSColor.black.withAlphaComponent(0.16).setFill()
            bounds.fill()
            return
        }

        let global = Geo.toCocoa(q)
        let local = NSRect(x: global.minX - win.frame.minX,
                           y: global.minY - win.frame.minY,
                           width: global.width,
                           height: global.height)

        // Dim only outside the selection; keep pixels inside 100% clear.
        let dimPath = NSBezierPath(rect: bounds)
        if local.intersects(bounds) {
            dimPath.append(NSBezierPath(rect: local))
            dimPath.windingRule = .evenOdd
        }
        NSColor.black.withAlphaComponent(0.18).setFill()
        dimPath.fill()

        if local.intersects(bounds) {
            let snapped = NSRect(
                x: floor(local.minX) + 0.5,
                y: floor(local.minY) + 0.5,
                width: max(round(local.width) - 1, 1),
                height: max(round(local.height) - 1, 1)
            )
            // Outer dark hairline for visibility on light backgrounds.
            let outer = NSBezierPath(rect: snapped.insetBy(dx: -0.5, dy: -0.5))
            outer.lineWidth = 1
            NSColor.black.withAlphaComponent(0.45).setStroke()
            outer.stroke()

            // Crisp white hairline matching macOS Screenshot.
            let inner = NSBezierPath(rect: snapped)
            inner.lineWidth = 1
            NSColor.white.withAlphaComponent(0.92).setStroke()
            inner.stroke()
        }

        if let qp = cursorPoint, let label, !label.isEmpty {
            let cocoaPt = Geo.toCocoa(point: qp)
            if win.frame.contains(cocoaPt) {
                let localPt = NSPoint(x: cocoaPt.x - win.frame.minX, y: cocoaPt.y - win.frame.minY)
                drawCursorBadge(label, near: localPt)
            }
        }
    }

    private func drawWindowPill(_ text: String, for rect: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.95)
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let pad = NSSize(width: 9, height: 4)
        let w = size.width + pad.width * 2
        let h = size.height + pad.height * 2

        let visibleRect = rect.intersection(bounds)
        guard !visibleRect.isNull else { return }

        // Sit calmly just above the window; if there is no room (e.g. maximized),
        // tuck neatly inside the top-left of the window instead of jumping to the bottom.
        var x = visibleRect.minX + 10
        var y = visibleRect.maxY + 6
        if y + h > bounds.maxY - 6 {
            y = visibleRect.maxY - h - 10
        }
        x = min(max(x, bounds.minX + 8), bounds.maxX - w - 8)
        y = min(max(y, bounds.minY + 8), bounds.maxY - h - 8)

        let pill = NSRect(x: x, y: y, width: w, height: h)
        let bg = NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6)
        NSColor.black.withAlphaComponent(0.68).setFill()
        bg.fill()
        NSColor.white.withAlphaComponent(0.16).setStroke()
        bg.lineWidth = 1
        bg.stroke()

        (text as NSString).draw(at: NSPoint(x: pill.minX + pad.width, y: pill.minY + pad.height),
                               withAttributes: attrs)
    }

    private func drawCursorBadge(_ text: String, near pt: NSPoint) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let pad = NSSize(width: 7, height: 3)
        let w = size.width + pad.width * 2
        let h = size.height + pad.height * 2

        var x = pt.x + 14
        var y = pt.y - h - 14
        if x + w > bounds.maxX - 8 { x = pt.x - w - 14 }
        if y < bounds.minY + 8 { y = pt.y + 14 }
        x = max(bounds.minX + 8, min(x, bounds.maxX - w - 8))
        y = max(bounds.minY + 8, min(y, bounds.maxY - h - 8))

        let pill = NSRect(x: x, y: y, width: w, height: h)
        let bg = NSBezierPath(roundedRect: pill, xRadius: 5, yRadius: 5)
        NSColor.black.withAlphaComponent(0.75).setFill()
        bg.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        bg.lineWidth = 0.75
        bg.stroke()

        (text as NSString).draw(at: NSPoint(x: pill.minX + pad.width, y: pill.minY + pad.height),
                               withAttributes: attrs)
    }
}
