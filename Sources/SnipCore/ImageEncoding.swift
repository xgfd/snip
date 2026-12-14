import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Fast PNG encoding and thumbnail decoding utilities usable off the main thread.
public enum ImageEncoding {

    private static let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Returns true if `data` begins with the standard 8-byte PNG signature.
    public static func hasPNGSignature(_ data: Data) -> Bool {
        data.count >= pngMagic.count && data.prefix(pngMagic.count).elementsEqual(pngMagic)
    }

    /// Encodes a `CGImage` directly to PNG via ImageIO without a TIFF round-trip.
    public static func encodePNG(_ cgImage: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// Encodes an `NSImage` to PNG, preferring direct `CGImage` extraction before
    /// falling back to `NSBitmapImageRep`.
    public static func encodePNG(_ image: NSImage) -> Data? {
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let png = encodePNG(cgImage) {
            return png
        }
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else {
            return nil
        }
        return rep.representation(using: .png, properties: [:])
    }

    /// Decodes image data (JPEG, TIFF, HEIC, WebP, PNG, etc.) to upright PNG bytes
    /// via ImageIO, applying EXIF orientation so portrait photos are never sideways.
    /// Safe to call on background threads.
    public static func transcodeToPNG(_ rawData: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(rawData as CFData, nil),
              let cgImage = decodeOrientedCGImage(from: src) else {
            return nil
        }
        return encodePNG(cgImage)
    }

    /// Reads an image file at `url` and returns upright PNG bytes (passing verified
    /// `.png` files through without re-encoding). Safe to call on background threads.
    public static func readFileAsPNG(at url: URL) -> Data? {
        if url.pathExtension.lowercased() == "png",
           let raw = try? Data(contentsOf: url),
           hasPNGSignature(raw) {
            return raw
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = decodeOrientedCGImage(from: src) else {
            return nil
        }
        return encodePNG(cgImage)
    }

    /// Decodes a memory-efficient downscaled thumbnail `CGImage` from an image file URL.
    public static func makeThumbnailCGImage(at url: URL, maxPixelSize: Int = 288) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return decodeThumbnail(from: src, maxPixelSize: maxPixelSize)
    }

    /// Decodes a memory-efficient downscaled thumbnail `CGImage` from raw image bytes.
    public static func makeThumbnailCGImage(from data: Data, maxPixelSize: Int = 288) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decodeThumbnail(from: src, maxPixelSize: maxPixelSize)
    }

    private static func decodeOrientedCGImage(from src: CGImageSource) -> CGImage? {
        guard let rawImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let rawOrient = props[kCGImagePropertyOrientation] as? UInt32,
              let orientation = CGImagePropertyOrientation(rawValue: rawOrient),
              orientation != .up else {
            return rawImage
        }
        return applyOrientation(orientation, to: rawImage) ?? rawImage
    }

    /// Returns a standard-range output-capable RGB `CGColorSpace` safe for
    /// 8-bit integer RGBA `CGContext` rendering (converting grayscale, CMYK,
    /// extended-range HDR, or input-only profiles cleanly to sRGB).
    public static func safeBitmapColorSpace(for colorSpace: CGColorSpace?) -> CGColorSpace {
        if let cs = colorSpace,
           cs.model == .rgb,
           cs.supportsOutput,
           !CGColorSpaceUsesExtendedRange(cs) {
            return cs
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    /// Bakes EXIF orientation into upright pixel buffers so PNG output displays
    /// identically across all viewers regardless of EXIF tag support.
    private static func applyOrientation(_ orientation: CGImagePropertyOrientation, to image: CGImage) -> CGImage? {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let swapped = orientation == .left || orientation == .leftMirrored
            || orientation == .right || orientation == .rightMirrored
        let outW = Int(swapped ? h : w)
        let outH = Int(swapped ? w : h)

        // Exact integer affine matrices mapping CGContext (bottom-left) coords:
        // x' = a*x + c*y + tx, y' = b*x + d*y + ty
        let transform: CGAffineTransform
        switch orientation {
        case .up:
            return image
        case .upMirrored:
            transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        case .down:
            transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case .downMirrored:
            transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        case .leftMirrored:
            transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)
        case .right:
            transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        case .rightMirrored:
            transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case .left:
            transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        }

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let preferredSpace = safeBitmapColorSpace(for: image.colorSpace)
        let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: preferredSpace,
            bitmapInfo: bitmapInfo
        ) ?? CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        )
        guard let ctx else { return nil }
        ctx.concatenate(transform)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private static func decodeThumbnail(from src: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}
