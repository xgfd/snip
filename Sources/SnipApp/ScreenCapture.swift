import AppKit
import ScreenCaptureKit
import SnipCore

enum ScreenCaptureError: LocalizedError {
    case noDisplay
    case encodingFailed
    case permissionDenied

    var errorDescription: String? {
        switch self {
        case .noDisplay:
            return "No active display was found to capture."
        case .encodingFailed:
            return "Failed to encode the captured screenshot."
        case .permissionDenied:
            return "Enable Screen Recording for Snip, then reopen Snip."
        }
    }
}

struct FrozenDisplay: @unchecked Sendable {
    let displayID: CGDirectDisplayID
    let frame: CGRect          // Quartz space (top-left origin, points)
    let image: CGImage         // Full native pixel resolution
}

struct DisplayMetrics: Sendable {
    let scale: CGFloat
    let colorSpaceName: String?
}

private struct DisplayCaptureJob: @unchecked Sendable {
    let displayID: CGDirectDisplayID
    let frame: CGRect
    let filter: SCContentFilter
    let config: SCStreamConfiguration
}

enum ScreenCapture {

    static var captureDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("snip", isDirectory: true)
    }

    @MainActor
    static func snapshotDisplayMetrics() -> (byID: [CGDirectDisplayID: DisplayMetrics], fallbackScale: CGFloat) {
        var map: [CGDirectDisplayID: DisplayMetrics] = [:]
        for screen in NSScreen.screens {
            if let id = displayID(for: screen) {
                map[id] = DisplayMetrics(
                    scale: screen.backingScaleFactor,
                    colorSpaceName: screen.colorSpace?.cgColorSpace?.name as String?
                )
            }
        }
        return (map, NSScreen.main?.backingScaleFactor ?? 2)
    }

    @MainActor
    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// Snapshot every active display concurrently BEFORE Snip activates or shows
    /// its overlay, so focus-dependent UI (menus, popovers, hover states, active
    /// window chrome) stays frozen exactly as it appeared when the hotkey fired.
    static func captureAllDisplays() async throws -> [FrozenDisplay] {
        let (metricsByID, fallbackScale) = await snapshotDisplayMetrics()
        let content = try await SCShareableContent.excludingDesktopWindows(false,
                                                                          onScreenWindowsOnly: true)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ours = content.windows.filter { $0.owningApplication?.processID == ownPID }

        let jobs: [DisplayCaptureJob] = content.displays.map { display in
            let metrics = metricsByID[display.displayID]
            let scale = metrics?.scale ?? fallbackScale
            let filter = SCContentFilter(display: display, excludingWindows: ours)
            let config = SCStreamConfiguration()
            config.width = max(Int(round(display.frame.width * scale)), 1)
            config.height = max(Int(round(display.frame.height * scale)), 1)
            if let csName = metrics?.colorSpaceName {
                config.colorSpaceName = csName as CFString
            }
            config.captureResolution = .best
            config.showsCursor = false
            config.scalesToFit = false
            return DisplayCaptureJob(
                displayID: display.displayID,
                frame: display.frame,
                filter: filter,
                config: config
            )
        }

        return await withTaskGroup(of: FrozenDisplay?.self) { group in
            for job in jobs {
                group.addTask {
                    guard let image = try? await SCScreenshotManager.captureImage(
                        contentFilter: job.filter,
                        configuration: job.config
                    ) else {
                        return nil
                    }
                    return FrozenDisplay(
                        displayID: job.displayID,
                        frame: job.frame,
                        image: image
                    )
                }
            }

            var results: [FrozenDisplay] = []
            for await item in group {
                if let item { results.append(item) }
            }
            return results
        }
    }

    /// Crop a Quartz-space rectangle out of the frozen display snapshots on a
    /// background thread (supports regions spanning multiple displays).
    static func cropAsync(frozenDisplays: [FrozenDisplay], rect: CGRect) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try cropSync(frozenDisplays: frozenDisplays, rect: rect)
        }.value
    }

    private static func cropSync(frozenDisplays: [FrozenDisplay], rect: CGRect) throws -> URL {
        guard !frozenDisplays.isEmpty else { throw ScreenCaptureError.noDisplay }

        let overlapping = frozenDisplays.filter { !$0.frame.intersection(rect).isNull && !$0.frame.intersection(rect).isEmpty }
        let targets: [FrozenDisplay]
        if !overlapping.isEmpty {
            targets = overlapping
        } else {
            let mid = CGPoint(x: rect.midX, y: rect.midY)
            if let fallback = frozenDisplays.first(where: { $0.frame.contains(mid) }) ?? frozenDisplays.first {
                targets = [fallback]
            } else {
                throw ScreenCaptureError.noDisplay
            }
        }

        // Fast path: selection lies on a single display.
        if targets.count == 1, let display = targets.first {
            let local = CGRect(
                x: rect.minX - display.frame.minX,
                y: rect.minY - display.frame.minY,
                width: rect.width,
                height: rect.height
            ).intersection(CGRect(origin: .zero, size: display.frame.size))

            guard local.width >= 1, local.height >= 1 else {
                throw ScreenCaptureError.encodingFailed
            }

            let scaleX = CGFloat(display.image.width) / max(display.frame.width, 1)
            let scaleY = CGFloat(display.image.height) / max(display.frame.height, 1)
            let pixelRect = CGRect(
                x: floor(local.minX * scaleX),
                y: floor(local.minY * scaleY),
                width: max(floor(local.width * scaleX), 1),
                height: max(floor(local.height * scaleY), 1)
            )
            guard let cropped = display.image.cropping(to: pixelRect) else {
                throw ScreenCaptureError.encodingFailed
            }
            return try write(cropped)
        }

        // Multi-display composite path: stitch overlapping pieces together.
        let maxScale = targets.map { CGFloat($0.image.width) / max($0.frame.width, 1) }.max() ?? 2.0
        let outW = max(Int(round(rect.width * maxScale)), 1)
        let outH = max(Int(round(rect.height * maxScale)), 1)
        let colorSpace = ImageEncoding.safeBitmapColorSpace(for: targets.first?.image.colorSpace)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) ?? CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else {
            throw ScreenCaptureError.encodingFailed
        }
        ctx.interpolationQuality = .high

        for display in targets {
            let inter = rect.intersection(display.frame)
            guard !inter.isNull, inter.width >= 1, inter.height >= 1 else { continue }

            let sx = CGFloat(display.image.width) / max(display.frame.width, 1)
            let sy = CGFloat(display.image.height) / max(display.frame.height, 1)
            let srcPx = CGRect(
                x: floor((inter.minX - display.frame.minX) * sx),
                y: floor((inter.minY - display.frame.minY) * sy),
                width: max(floor(inter.width * sx), 1),
                height: max(floor(inter.height * sy), 1)
            )
            guard let sub = display.image.cropping(to: srcPx) else { continue }

            // CGContext is bottom-left origin; Quartz rect is top-left origin.
            let dstX = (inter.minX - rect.minX) * maxScale
            let dstTop = (inter.minY - rect.minY) * maxScale
            let dstW = inter.width * maxScale
            let dstH = inter.height * maxScale
            let dstRect = CGRect(x: dstX, y: CGFloat(outH) - dstTop - dstH, width: dstW, height: dstH)
            ctx.draw(sub, in: dstRect)
        }

        guard let stitched = ctx.makeImage() else {
            throw ScreenCaptureError.encodingFailed
        }
        return try write(stitched)
    }

    /// Capture one specific window cleanly via ScreenCaptureKit, excluding any
    /// overlapping windows and drop shadow padding. Falls back to `fallbackRect`.
    static func capture(windowID: CGWindowID, fallbackRect: CGRect) async throws -> URL {
        let (metricsByID, fallbackScale) = await snapshotDisplayMetrics()
        let content = try await SCShareableContent.excludingDesktopWindows(false,
                                                                          onScreenWindowsOnly: true)
        guard let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
            return try await capture(rect: fallbackRect)
        }

        let mid = CGPoint(x: scWindow.frame.midX, y: scWindow.frame.midY)
        let display = content.displays.first(where: { $0.frame.contains(mid) }) ?? content.displays.first
        let metrics = display.flatMap { metricsByID[$0.displayID] }
        let scale = metrics?.scale ?? fallbackScale

        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = SCStreamConfiguration()
        config.ignoreShadowsSingleWindow = true
        config.width = max(Int(round(scWindow.frame.width * scale)), 1)
        config.height = max(Int(round(scWindow.frame.height * scale)), 1)
        if let csName = metrics?.colorSpaceName {
            config.colorSpaceName = csName as CFString
        }
        config.captureResolution = .best
        config.showsCursor = false
        config.scalesToFit = true

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter,
                                                              configuration: config)
        return try await writeAsync(image)
    }

    /// Capture one rectangle of the screen, excluding Snip's own windows.
    /// `rect` is in Quartz space (top-left origin, global).
    static func capture(rect: CGRect) async throws -> URL {
        let (metricsByID, fallbackScale) = await snapshotDisplayMetrics()
        let content = try await SCShareableContent.excludingDesktopWindows(false,
                                                                          onScreenWindowsOnly: true)

        let mid = CGPoint(x: rect.midX, y: rect.midY)
        guard let display = content.displays.first(where: { $0.frame.contains(mid) })
                ?? content.displays.first
        else { throw ScreenCaptureError.noDisplay }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ours = content.windows.filter { $0.owningApplication?.processID == ownPID }
        let filter = SCContentFilter(display: display, excludingWindows: ours)

        let local = CGRect(x: rect.minX - display.frame.minX,
                           y: rect.minY - display.frame.minY,
                           width: rect.width,
                           height: rect.height)
            .intersection(CGRect(origin: .zero, size: CGSize(width: display.frame.width,
                                                             height: display.frame.height)))

        let metrics = metricsByID[display.displayID]
        let scale = metrics?.scale ?? fallbackScale
        let config = SCStreamConfiguration()
        config.sourceRect = local
        config.width = max(Int(round(local.width * scale)), 1)
        config.height = max(Int(round(local.height * scale)), 1)
        if let csName = metrics?.colorSpaceName {
            config.colorSpaceName = csName as CFString
        }
        config.captureResolution = .best
        config.showsCursor = false
        config.scalesToFit = false

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter,
                                                              configuration: config)
        return try await writeAsync(image)
    }

    /// Remove temp screenshots older than 24 hours (or beyond the 30 most recent).
    static func pruneOldCaptures() {
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let dir = captureDirectory
            guard let files = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return }

            let dated: [(url: URL, mtime: Date)] = files
                .filter { $0.pathExtension.lowercased() == "png" }
                .map { url in
                    let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return (url, mtime)
                }
                .sorted { $0.mtime > $1.mtime }

            let cutoff = Date().addingTimeInterval(-24 * 3600)
            for (idx, entry) in dated.enumerated() {
                if idx >= 30 || entry.mtime < cutoff {
                    try? fm.removeItem(at: entry.url)
                }
            }
        }
    }

    private static func writeAsync(_ cgImage: CGImage) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try write(cgImage)
        }.value
    }

    private static func write(_ cgImage: CGImage) throws -> URL {
        guard let data = ImageEncoding.encodePNG(cgImage) else {
            throw ScreenCaptureError.encodingFailed
        }
        let dir = captureDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suffix = UUID().uuidString.prefix(8)
        let url = dir.appendingPathComponent("snip-\(Int(Date().timeIntervalSince1970 * 1000))-\(suffix).png")
        try data.write(to: url)
        return url
    }
}
