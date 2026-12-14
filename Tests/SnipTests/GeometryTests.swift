import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SnipCore

@Suite("Geometry & ImageEncoding")
struct GeometryAndImageEncodingTests {

    @Test("Quartz and Cocoa rect conversions round-trip cleanly")
    func rectRoundTrip() {
        let maxY: CGFloat = 1080
        let quartz = CGRect(x: 100, y: 40, width: 320, height: 200)
        let cocoa = Geo.toCocoa(quartz, primaryMaxY: maxY)
        #expect(cocoa == NSRect(x: 100, y: 840, width: 320, height: 200))
        #expect(Geo.toQuartz(cocoa, primaryMaxY: maxY) == quartz)
    }

    @Test("Quartz and Cocoa conversions handle secondary display negative coordinates")
    func secondaryDisplayCoordinates() {
        let maxY: CGFloat = 1117
        let abovePrimary = CGRect(x: -1920, y: -500, width: 600, height: 400)
        let cocoa = Geo.toCocoa(abovePrimary, primaryMaxY: maxY)
        #expect(cocoa == NSRect(x: -1920, y: 1217, width: 600, height: 400))
        #expect(Geo.toQuartz(cocoa, primaryMaxY: maxY) == abovePrimary)
    }

    @Test("Quartz and Cocoa point conversions round-trip")
    func pointRoundTrip() {
        let maxY: CGFloat = 900
        let qPt = CGPoint(x: 250, y: 125)
        let cPt = Geo.toCocoa(point: qPt, primaryMaxY: maxY)
        #expect(cPt == NSPoint(x: 250, y: 775))
        #expect(Geo.toQuartz(point: cPt, primaryMaxY: maxY) == qPt)
    }

    @Test("Geo.rect normalizes drag points in all four quadrants")
    func rectFromPoints() {
        let expected = CGRect(x: 10, y: 20, width: 100, height: 50)
        #expect(Geo.rect(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 110, y: 70)) == expected)
        #expect(Geo.rect(from: CGPoint(x: 110, y: 70), to: CGPoint(x: 10, y: 20)) == expected)
        #expect(Geo.rect(from: CGPoint(x: 10, y: 70), to: CGPoint(x: 110, y: 20)) == expected)
        #expect(Geo.rect(from: CGPoint(x: 110, y: 20), to: CGPoint(x: 10, y: 70)) == expected)
    }

    @Test("ImageEncoding produces valid PNG bytes and transcodes cleanly")
    func pngEncodeAndTranscode() throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            Issue.record("Failed to create CGContext")
            return
        }
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let cgImage = try #require(ctx.makeImage())

        let png = try #require(ImageEncoding.encodePNG(cgImage))
        // PNG magic header: 89 50 4E 47 0D 0A 1A 0A
        #expect(Array(png.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        let transcoded = try #require(ImageEncoding.transcodeToPNG(png))
        #expect(Array(transcoded.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        #expect(ImageEncoding.hasPNGSignature(png))
        #expect(!ImageEncoding.hasPNGSignature(Data("not a png".utf8)))

        let thumb = try #require(ImageEncoding.makeThumbnailCGImage(from: png, maxPixelSize: 64))
        #expect(thumb.width <= 64 && thumb.height <= 64)

        let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: 4, height: 4))
        let fromNSImage = try #require(ImageEncoding.encodePNG(nsImage))
        #expect(ImageEncoding.hasPNGSignature(fromNSImage))
    }

    @Test("transcodeToPNG and readFileAsPNG apply all 8 EXIF orientations and grayscale rotation accurately")
    func appliesAllEXIFOrientations() throws {
        // Paint a 4x2 lossless RGBA source with 4 distinct corner pixels (top-left origin):
        //   TL = Red (255,0,0),   TR = Green (0,255,0)
        //   BL = Blue (0,0,255),  BR = White (255,255,255)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: 4,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            Issue.record("Failed to create CGContext")
            return
        }
        // In CGContext (bottom-left origin): y=1 is Top row, y=0 is Bottom row.
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1); ctx.fill(CGRect(x: 0, y: 1, width: 2, height: 1)) // TL Red
        ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1); ctx.fill(CGRect(x: 2, y: 1, width: 2, height: 1)) // TR Green
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 1)) // BL Blue
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1); ctx.fill(CGRect(x: 2, y: 0, width: 2, height: 1)) // BR White
        let baseImg = try #require(ctx.makeImage())

        enum CornerColor: Equatable { case red, green, blue, white, other }
        func sampleCorners(_ img: CGImage) -> (tl: CornerColor, tr: CornerColor, bl: CornerColor, br: CornerColor) {
            let w = img.width
            let h = img.height
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            let bctx = CGContext(
                data: &bytes,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: srgb,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            bctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            func classify(x: Int, yTop: Int) -> CornerColor {
                let off = (yTop * w + x) * 4
                let r = bytes[off], g = bytes[off + 1], b = bytes[off + 2], a = bytes[off + 3]
                guard a > 240 else { return .other }
                if r > 200 && g < 50 && b < 50 { return .red }
                if r < 50 && g > 200 && b < 50 { return .green }
                if r < 50 && g < 50 && b > 200 { return .blue }
                if r > 200 && g > 200 && b > 200 { return .white }
                return .other
            }
            return (
                classify(x: 0, yTop: 0),
                classify(x: w - 1, yTop: 0),
                classify(x: 0, yTop: h - 1),
                classify(x: w - 1, yTop: h - 1)
            )
        }

        // Expected upright corners (TL, TR, BL, BR) and dimensions for all 8 TIFF/EXIF orientations:
        let cases: [(CGImagePropertyOrientation, Int, Int, CornerColor, CornerColor, CornerColor, CornerColor)] = [
            (.up,            4, 2, .red,   .green, .blue,  .white),
            (.upMirrored,    4, 2, .green, .red,   .white, .blue),
            (.down,          4, 2, .white, .blue,  .green, .red),
            (.downMirrored,  4, 2, .blue,  .white, .red,   .green),
            (.leftMirrored,  2, 4, .red,   .blue,  .green, .white),
            (.right,         2, 4, .blue,  .red,   .white, .green),
            (.rightMirrored, 2, 4, .white, .green, .blue,  .red),
            (.left,          2, 4, .green, .white, .red,   .blue),
        ]

        for (orient, expW, expH, expTL, expTR, expBL, expBR) in cases {
            let tiffOut = NSMutableData()
            let dest = try #require(CGImageDestinationCreateWithData(
                tiffOut as CFMutableData,
                UTType.tiff.identifier as CFString,
                1,
                nil
            ))
            let props: [CFString: Any] = [kCGImagePropertyOrientation: orient.rawValue]
            CGImageDestinationAddImage(dest, baseImg, props as CFDictionary)
            #expect(CGImageDestinationFinalize(dest))

            let transcoded = try #require(ImageEncoding.transcodeToPNG(tiffOut as Data))
            let decodedSrc = try #require(CGImageSourceCreateWithData(transcoded as CFData, nil))
            let upright = try #require(CGImageSourceCreateImageAtIndex(decodedSrc, 0, nil))
            #expect(upright.width == expW, "Width mismatch for orientation \(orient.rawValue)")
            #expect(upright.height == expH, "Height mismatch for orientation \(orient.rawValue)")
            let actual = sampleCorners(upright)
            #expect(actual.tl == expTL, "TL mismatch for orientation \(orient.rawValue)")
            #expect(actual.tr == expTR, "TR mismatch for orientation \(orient.rawValue)")
            #expect(actual.bl == expBL, "BL mismatch for orientation \(orient.rawValue)")
            #expect(actual.br == expBR, "BR mismatch for orientation \(orient.rawValue)")
        }

        // Also verify non-RGB (Grayscale) EXIF-rotated image file via readFileAsPNG.
        let graySpace = CGColorSpaceCreateDeviceGray()
        let grayCtx = try #require(CGContext(
            data: nil,
            width: 6,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        grayCtx.setFillColor(gray: 0.7, alpha: 1.0)
        grayCtx.fill(CGRect(x: 0, y: 0, width: 6, height: 2))
        let grayImg = try #require(grayCtx.makeImage())

        let tmpGray = FileManager.default.temporaryDirectory
            .appendingPathComponent("exif-gray-\(UUID().uuidString).tiff")
        let grayDest = try #require(CGImageDestinationCreateWithURL(
            tmpGray as CFURL,
            UTType.tiff.identifier as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(grayDest, grayImg, [kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue] as CFDictionary)
        #expect(CGImageDestinationFinalize(grayDest))
        defer { try? FileManager.default.removeItem(at: tmpGray) }

        let grayPNG = try #require(ImageEncoding.readFileAsPNG(at: tmpGray))
        let graySrc = try #require(CGImageSourceCreateWithData(grayPNG as CFData, nil))
        let grayUpright = try #require(CGImageSourceCreateImageAtIndex(graySrc, 0, nil))
        #expect(grayUpright.width == 2)
        #expect(grayUpright.height == 6)

        // Verify extended-range RGB color spaces (HDR HEIC / XDR) safely fall back to sRGB.
        let extSRGB = CGColorSpace(name: CGColorSpace.extendedSRGB)
        let safeCS = ImageEncoding.safeBitmapColorSpace(for: extSRGB)
        #expect(safeCS.model == .rgb && safeCS.supportsOutput && !CGColorSpaceUsesExtendedRange(safeCS))
    }

    @Test("readFileAsPNG rejects spoofed text files with .png extension")
    func rejectsSpoofedPNGExtension() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("spoofed-\(UUID().uuidString).png")
        try "hello plain text".write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }
        #expect(ImageEncoding.readFileAsPNG(at: tmp) == nil)
    }

    @Test("SelectionContext rounds headline dimensions and omits empty subhead fields")
    func selectionContextFormatting() {
        let ctx = SelectionContext(
            kind: .region,
            rect: CGRect(x: 10, y: 20, width: 100.7, height: 49.6),
            appName: "",
            windowTitle: "My Window",
            imagePath: URL(fileURLWithPath: "/tmp/a.png")
        )
        #expect(ctx.headline == "Region 101×50")
        #expect(ctx.subhead == "My Window")
        let md = ctx.markdown(index: 2)
        #expect(md.contains("<snip-selection index=\"2\">"))
        #expect(!md.contains("app:"))
        #expect(md.contains("screenshot: attached (#2)"))
    }
}
