import CoreGraphics
import Foundation
import ImageIO
import JournalCore
import UniformTypeIdentifiers

enum ImageCodec {
    /// Grayscale thumbnail for change detection.
    static func thumbnail(of image: CGImage, width: Int = 96, height: Int = 60) -> Thumbnail {
        var luma = [UInt8](repeating: 0, count: width * height)
        luma.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            )
            context?.interpolationQuality = .low
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return Thumbnail(width: width, height: height, luma: luma)
    }

    /// HEIC, long side capped so a week stays a few GB.
    static func writeHEIC(_ image: CGImage, to url: URL, maxPixelSize: Int = 1600, quality: Double = 0.5) throws {
        try write(image, to: url, as: .heic, maxPixelSize: maxPixelSize, quality: quality)
    }

    /// A Show & Tell frame as JPEG, which every agent opens; long side capped near what they look at anyway.
    static func writeJPEG(_ image: CGImage, to url: URL, maxPixelSize: Int = 2000, quality: Double = 0.85) throws {
        try write(image, to: url, as: .jpeg, maxPixelSize: maxPixelSize, quality: quality)
    }

    private static func write(_ image: CGImage, to url: URL, as type: UTType, maxPixelSize: Int, quality: Double) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        let longSide = max(image.width, image.height)
        let scaled = longSide > maxPixelSize ? resized(image, by: Double(maxPixelSize) / Double(longSide)) : image
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// A screenshot as JPEG for the decision model, long side capped.
    static func jpeg(at url: URL, maxPixelSize: Int = 1024, quality: Double = 0.7) -> Data? {
        guard let image = preview(at: url, maxPixelSize: maxPixelSize) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// A screenshot scaled down as it is decoded, so a small copy never costs the full image.
    static func preview(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary)
    }

    private static func resized(_ image: CGImage, by scale: Double) -> CGImage {
        let width = Int(Double(image.width) * scale), height = Int(Double(image.height) * scale)
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }
}
