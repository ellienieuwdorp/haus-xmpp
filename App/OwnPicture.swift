import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Drawn anew into a small sRGB square, so nothing but pixels of the original leaves the device: no location, camera,
// date or embedded thumbnail. XEP-0084 asks for PNG.
enum OwnPicture {
    enum Failure: Error { case unreadable }

    // Servers commonly end a stream over a stanza past 256 KiB, and base64 adds a third.
    static let maximumBytes = 150_000

    static func prepare(_ original: Data) throws -> (png: Data, side: Int) {
        guard let source = CGImageSourceCreateWithData(original as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw Failure.unreadable }
        // The thumbnail is bounded by its longer side; the crop keeps the shorter one.
        let pixels = min(AvatarStore.maximumPixels, AvatarStore.thumbnailPixels * max(width, height) / min(width, height) + 1)
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw Failure.unreadable }
        let largest = min(AvatarStore.thumbnailPixels, image.width, image.height)
        for side in [largest, largest * 3 / 4, largest / 2] where side > 0 {
            guard let square = square(image, side: side), let png = png(square) else { throw Failure.unreadable }
            if png.count <= maximumBytes { return (png, side) }
        }
        throw Failure.unreadable
    }

    private static func square(_ image: CGImage, side: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(bounds)
        context.interpolationQuality = .high
        let scale = CGFloat(side) / CGFloat(min(image.width, image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        context.draw(image, in: CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                                       width: size.width, height: size.height))
        return context.makeImage()
    }

    private static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
