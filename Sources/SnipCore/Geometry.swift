import AppKit

/// Snip lives between two coordinate spaces and almost every layout bug comes
/// from confusing them:
///
///   * Quartz / CGWindowList / ScreenCaptureKit — origin top-left of the
///     *primary* display, y grows downward.
///   * AppKit — origin bottom-left of the primary display, y grows upward.
///     Everything to do with NSWindow, NSScreen, and NSEvent.mouseLocation.
///
/// Convert at the boundary, never in the middle of drawing code.
public enum Geo {

    /// Top edge of the primary (menu-bar) screen in AppKit coordinates.
    /// NSScreen.screens[0] is documented to be the menu-bar screen.
    @MainActor
    public static var primaryMaxY: CGFloat {
        NSScreen.screens.first?.frame.maxY ?? 0
    }

    public static func toCocoa(_ r: CGRect, primaryMaxY maxY: CGFloat) -> NSRect {
        NSRect(x: r.minX, y: maxY - r.maxY, width: r.width, height: r.height)
    }

    @MainActor
    public static func toCocoa(_ r: CGRect) -> NSRect {
        toCocoa(r, primaryMaxY: primaryMaxY)
    }

    public static func toQuartz(_ r: NSRect, primaryMaxY maxY: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: maxY - r.maxY, width: r.width, height: r.height)
    }

    @MainActor
    public static func toQuartz(_ r: NSRect) -> CGRect {
        toQuartz(r, primaryMaxY: primaryMaxY)
    }

    public static func toCocoa(point p: CGPoint, primaryMaxY maxY: CGFloat) -> NSPoint {
        NSPoint(x: p.x, y: maxY - p.y)
    }

    @MainActor
    public static func toCocoa(point p: CGPoint) -> NSPoint {
        toCocoa(point: p, primaryMaxY: primaryMaxY)
    }

    public static func toQuartz(point p: NSPoint, primaryMaxY maxY: CGFloat) -> CGPoint {
        CGPoint(x: p.x, y: maxY - p.y)
    }

    @MainActor
    public static func toQuartz(point p: NSPoint) -> CGPoint {
        toQuartz(point: p, primaryMaxY: primaryMaxY)
    }

    /// Screen containing a Quartz-space point (uses inclusive bounds so edge
    /// coordinates like top-edge `y == 0` still resolve to the right display).
    @MainActor
    public static func screen(containingQuartz p: CGPoint) -> NSScreen? {
        let c = toCocoa(point: p)
        return NSScreen.screens.first { s in
            let f = s.frame
            return c.x >= f.minX && c.x <= f.maxX && c.y >= f.minY && c.y <= f.maxY
        } ?? NSScreen.main
    }

    public static func rect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(a.x - b.x),
            height: abs(a.y - b.y)
        )
    }
}
