import AppKit
import SwiftUI

private final class NonActivatingToastPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct ConnectionToastView: View {
    let summary: String
    let detail: String?
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text("Snip Connection")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            Button("Retry", action: onRetry)
                .controlSize(.small)
                .buttonStyle(.bordered)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: 356)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.45), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
        .padding(8)
        .help(detail ?? summary)
    }
}

/// Non-activating top-right floating banner shown once when an active remote
/// connection expires, without stealing focus or requiring Notification Center permissions.
@MainActor
final class ConnectionToastController {
    static let shared = ConnectionToastController()

    private var panel: NonActivatingToastPanel?
    private var dismissTask: Task<Void, Never>?

    func show(warning: BackendConnectionWarning, onRetry: @escaping @MainActor () -> Void) {
        dismiss()

        let view = ConnectionToastView(
            summary: warning.summary,
            detail: warning.detail,
            onRetry: { [weak self] in
                self?.dismiss()
                onRetry()
            },
            onDismiss: { [weak self] in
                self?.dismiss()
            }
        )
        let hostingView = NSHostingView(rootView: view)
        hostingView.layoutSubtreeIfNeeded()
        let size = hostingView.fittingSize

        let panel = NonActivatingToastPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isReleasedWhenClosed = false
        panel.contentView = hostingView

        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(
            x: visible.maxX - size.width - 10,
            y: visible.maxY - size.height - 8
        )
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
        self.panel = panel

        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(9))
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        let old = panel
        panel = nil
        old?.contentView = nil
        old?.orderOut(nil)
        old?.close()
    }
}
