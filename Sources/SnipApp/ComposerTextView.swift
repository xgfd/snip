import AppKit
import SwiftUI

private final class AutoWrapScrollView: NSScrollView {
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        if let tv = documentView as? NSTextView {
            let w = contentSize.width
            if w > 0, abs(tv.frame.width - w) > 0.5 {
                tv.frame.size.width = w
                tv.textContainer?.containerSize = NSSize(width: w, height: CGFloat.greatestFiniteMagnitude)
            }
        }
        onLayout?()
    }
}

/// Native scrollable, auto-growing multiline AppKit text view for the composer.
/// Supports smooth vertical scrolling, Enter-to-send, Shift+Enter newline,
/// IME composition, and native undo/copy/paste.
struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    var focusTick: Int
    var onSubmit: () -> Void
    var onHeightChange: (CGFloat) -> Void

    static let minHeight: CGFloat = 22
    static let maxAutoHeight: CGFloat = 104

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = AutoWrapScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.allowsUndo = true
        textView.font = NSFont.systemFont(ofSize: 13)
        textView.textColor = .labelColor
        textView.insertionPointColor = .controlAccentColor
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: Self.minHeight)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.string = text

        scrollView.documentView = textView
        scrollView.onLayout = { [weak coord = context.coordinator] in
            coord?.recalculateHeight()
        }
        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }

        if textView.string != text {
            let oldRange = textView.selectedRange()
            let oldLen = (textView.string as NSString).length
            let wasAtEnd = (oldRange.location == oldLen && oldRange.length == 0)
            textView.string = text
            let newLen = (text as NSString).length
            let nextLoc = wasAtEnd ? newLen : min(oldRange.location, newLen)
            let nextRange = NSRange(location: nextLoc, length: 0)
            textView.setSelectedRange(nextRange)
            textView.scrollRangeToVisible(nextRange)
            context.coordinator.recalculateHeight()
        }

        if context.coordinator.lastFocusTick != focusTick {
            context.coordinator.lastFocusTick = focusTick
            Task { @MainActor in
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        weak var textView: NSTextView?
        var lastFocusTick: Int = -1
        private var lastReportedHeight: CGFloat = 0

        init(_ parent: ComposerTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            let next = tv.string
            if parent.text != next {
                parent.text = next
            }
            recalculateHeight()
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                if textView.hasMarkedText() { return false }
                let mods = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
                if mods.contains(.shift) || mods.contains(.option) {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                parent.onSubmit()
                return true
            }
            return false
        }

        func recalculateHeight() {
            guard let tv = textView,
                  let lm = tv.layoutManager,
                  let tc = tv.textContainer,
                  tv.bounds.width > 1,
                  tc.containerSize.width > 1 else { return }
            lm.ensureLayout(for: tc)
            let used = lm.usedRect(for: tc).height + tv.textContainerInset.height * 2 + 2
            let clamped = min(max(ceil(used), ComposerTextView.minHeight), ComposerTextView.maxAutoHeight)
            if abs(clamped - lastReportedHeight) > 0.5 {
                lastReportedHeight = clamped
                Task { @MainActor [weak self] in
                    self?.parent.onHeightChange(clamped)
                }
            }
        }
    }
}
