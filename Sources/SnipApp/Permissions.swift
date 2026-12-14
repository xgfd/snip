import AppKit
import ApplicationServices
import CoreGraphics

/// Core Snip capture only requires Screen Recording (via ScreenCaptureKit and
/// CGWindowList window titles). Accessibility is only needed if falling back
/// to legacy Cmd+V keystroke automation for Antigravity Desktop.
enum Permissions {

    static func accessibilityTrusted(prompting: Bool) -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": prompting] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func screenRecordingGranted() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func openScreenRecordingSettings() {
        open("Privacy_ScreenCapture")
    }

    private static func open(_ anchor: String) {
        let s = "x-apple.systempreferences:com.apple.preference.security?\(anchor)"
        if let url = URL(string: s) { NSWorkspace.shared.open(url) }
    }
}
