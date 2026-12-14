import AppKit

/// Everything Snip knows about one capture selection.
public struct SelectionContext: Sendable {

    public enum Kind: Sendable {
        case window         // full application window
        case region         // freehand rectangle
        case screen         // full display
    }

    public var kind: Kind
    public var rect: CGRect                        // Quartz space
    public var windowID: CGWindowID?
    public var appName: String?
    public var bundleID: String?
    public var pid: pid_t?
    public var windowTitle: String?
    public var windowFrame: CGRect?
    public var imagePath: URL?

    public init(
        kind: Kind,
        rect: CGRect,
        windowID: CGWindowID? = nil,
        appName: String? = nil,
        bundleID: String? = nil,
        pid: pid_t? = nil,
        windowTitle: String? = nil,
        windowFrame: CGRect? = nil,
        imagePath: URL? = nil
    ) {
        self.kind = kind
        self.rect = rect
        self.windowID = windowID
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.windowTitle = windowTitle
        self.windowFrame = windowFrame
        self.imagePath = imagePath
    }

    public var headline: String {
        let w = Int(round(rect.width))
        let h = Int(round(rect.height))
        switch kind {
        case .region:
            return "Region \(w)×\(h)"
        case .window:
            return "Window \(w)×\(h)"
        case .screen:
            return "Screen \(w)×\(h)"
        }
    }

    public var subhead: String {
        [appName, windowTitle]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " — ")
    }

    /// Metadata prepended ahead of the user's question.
    public func markdown(index: Int? = nil) -> String {
        let openTag: String
        if let index {
            openTag = "<snip-selection index=\"\(index)\">"
        } else {
            openTag = "<snip-selection>"
        }
        var out: [String] = [openTag]

        if let appName, !appName.isEmpty {
            var line = "app: \(appName)"
            if let bundleID, !bundleID.isEmpty {
                line += " (\(bundleID)"
                if let pid { line += ", pid \(pid)" }
                line += ")"
            }
            out.append(line)
        }
        if let windowTitle, !windowTitle.isEmpty { out.append("window: \"\(windowTitle)\"") }
        if let f = windowFrame { out.append("window frame: \(fmt(f))") }

        switch kind {
        case .region:
            out.append("selection: hand-drawn region \(fmt(rect))")
        case .window:
            out.append("selection: window \(fmt(rect))")
        case .screen:
            out.append("selection: display \(fmt(rect))")
        }

        if imagePath != nil {
            if let index {
                out.append("screenshot: attached (#\(index))")
            } else {
                out.append("screenshot: attached to this message")
            }
        }
        out.append("</snip-selection>")
        return out.joined(separator: "\n")
    }

    private func fmt(_ r: CGRect) -> String {
        "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height))"
    }
}
