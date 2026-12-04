import CoreGraphics
import Foundation
import ImageIO

// Applies an `ImageEdit` with CoreGraphics alone, so the same pixels come out on both platforms and in tests. ImageIO's
// thumbnail path applies the EXIF orientation and never inflates more of the original than the output needs.
enum MediaEditRenderer {
    static func uprightSize(of source: CGImageSource) -> CGSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? UInt32 ?? 1
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    static func upright(_ source: CGImageSource, maxPixels: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, cheapPixels(source, maxPixels)), kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    // ImageIO decodes at 1/2, 1/4 or 1/8 of the side. One only just too small costs four times the memory at the next step.
    private static func cheapPixels(_ source: CGImageSource, _ maxPixels: Int) -> Int {
        guard let size = uprightSize(of: source) else { return maxPixels }
        let side = Int(max(size.width, size.height))
        return [2, 4, 8].map { side / $0 }.first { $0 <= maxPixels && $0 * 100 >= maxPixels * 97 } ?? maxPixels
    }

    // An extension may use about 120 MB, so it works on smaller pictures and a tight crop comes out smaller.
    static let isExtension = Bundle.main.bundleURL.pathExtension == "appex"

    static func render(_ source: CGImageSource, edit: ImageEdit, maxPixels: Int) -> CGImage? {
        guard let size = uprightSize(of: source) else { return nil }
        let crop = edit.pixelRect(in: ImageEdit.turnedSize(size, quarterTurns: edit.quarterTurns))
        let scale = min(1, Double(maxPixels) / max(crop.width, crop.height))
        let longest = Int((max(size.width, size.height) * scale).rounded(.up))
        guard let image = upright(source, maxPixels: isExtension ? min(longest, maxPixels) : longest) else { return nil }
        return render(image, edit: edit, maxPixels: maxPixels)
    }

    static func render(_ image: CGImage, edit: ImageEdit, maxPixels: Int) -> CGImage? {
        let upright = CGSize(width: image.width, height: image.height)
        let crop = edit.pixelRect(in: ImageEdit.turnedSize(upright, quarterTurns: edit.quarterTurns))
        let scale = min(1, Double(maxPixels) / max(crop.width, crop.height))
        let width = max(1, Int((crop.width * scale).rounded())), height = max(1, Int((crop.height * scale).rounded()))
        guard let context = context(width: width, height: height, like: image) else { return nil }
        context.interpolationQuality = .high
        context.saveGState()
        // The model's transforms have the origin at the top left; CoreGraphics has it at the bottom left.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: CGFloat(width) / crop.width, y: -CGFloat(height) / crop.height)
        context.concatenate(edit.cut(crop))
        context.concatenate(edit.placement(of: upright))
        context.translateBy(x: 0, y: upright.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: upright))
        context.restoreGState()
        if let drawing = edit.drawing { context.draw(drawing, in: CGRect(x: 0, y: 0, width: width, height: height)) }
        return context.makeImage()
    }

    // Keeps a wide-gamut original's colour space; anything that is not RGB draws into sRGB.
    private static func context(width: Int, height: Int, like image: CGImage) -> CGContext? {
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard let space else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
}
