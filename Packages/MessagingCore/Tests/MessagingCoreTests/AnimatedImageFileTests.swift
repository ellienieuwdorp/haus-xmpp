import Foundation
import ImageIO
import MessagingCore
import Testing
import UniformTypeIdentifiers

// Synthetic files with a marker in every place that can carry text or a position.
struct AnimatedImageFileTests {
    private static let secret = "51.5007,-0.1246"

    @Test(arguments: [AnimatedImageFile.Format.gif, .png, .webp])
    func anAnimationKeepsItsFramesAndLosesItsMetadata(format: AnimatedImageFile.Format) throws {
        let original = try Self.file(format)
        #expect(original.range(of: Data(Self.secret.utf8)) != nil)
        // A slice, as a file's data can arrive with any start index.
        let file = try #require(AnimatedImageFile((Data([0]) + original).dropFirst()))
        #expect(file.format == format && file.width == 4 && file.height == 4)
        let cleaned = file.pieces.reduce(Data(), +)
        #expect(cleaned.count == file.size)
        #expect(cleaned.range(of: Data(Self.secret.utf8)) == nil)
        let source = try #require(CGImageSourceCreateWithData(cleaned as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType(mimeType: format.mediaType)?.identifier)
        #expect(CGImageSourceGetCount(source) == 2)
        for index in 0 ..< 2 { #expect(CGImageSourceCreateImageAtIndex(source, index, nil)?.width == 4) }
        #expect(AnimatedImageFile(cleaned)?.pieces.reduce(Data(), +) == cleaned, "a clean file stays as it is")
    }

    @Test func aStillIsNotAnAnimation() throws {
        for type in [UTType.gif, .png, .jpeg] { #expect(AnimatedImageFile(try Self.encoded(type, frames: 1)) == nil) }
    }

    // Cut anywhere, a file is refused or keeps whole frames; it never reads past its end.
    @Test(arguments: [AnimatedImageFile.Format.gif, .png, .webp])
    func aCutFileNeverReadsPastItsEnd(format: AnimatedImageFile.Format) throws {
        let original = try Self.file(format)
        for length in 0 ..< original.count {
            guard let file = AnimatedImageFile(original.prefix(length)) else { continue }
            #expect(file.size <= length + 12)
        }
    }

    @Test func aWebPKeepsItsFramesWithStrayDataBehindThem() throws {
        let original = try Self.file(.webp)
        let cleaned = AnimatedImageFile(original)?.pieces
        for stray in [Self.chunk("VP8X", []), Array("stray bytes, no chunk".utf8)] {
            #expect(try #require(AnimatedImageFile(original + stray)).pieces == cleaned)
        }
    }

    private static func file(_ format: AnimatedImageFile.Format) throws -> Data {
        switch format {
        case .gif:
            var gif = try encoded(.gif, frames: 2)
            // Before the trailer: a comment and an XMP application block.
            let text = [UInt8(secret.utf8.count)] + Array(secret.utf8) + [0]
            gif.insert(contentsOf: [0x21, 0xFE] + text + [0x21, 0xFF, 0x0B] + Array("XMP DataXMP".utf8) + text, at: gif.count - 1)
            return gif
        case .png:
            var png = try encoded(.png, frames: 2)
            // After IHDR. Decoders skip an ancillary chunk with a wrong checksum.
            let text = Array(("Location\0" + secret).utf8)
            png.insert(contentsOf: [0, 0, 0, UInt8(text.count)] + Array("tEXt".utf8) + text + [0, 0, 0, 0], at: 33)
            return png
        case .webp:
            // ImageIO writes no WebP: two frames of one lossless block each, with unknown data inside a frame too.
            let frame = chunk("ANMF", [0, 0, 0, 0, 0, 0, 3, 0, 0, 3, 0, 0, 100, 0, 0, 0] + chunk("VP8L", pixels) + chunk("NOTE", Array(secret.utf8)))
            let body = chunk("VP8X", [0x0E, 0, 0, 0, 3, 0, 0, 3, 0, 0]) + chunk("ANIM", [0, 0, 0, 0, 0, 0]) + frame + frame
                + chunk("EXIF", Array(secret.utf8)) + chunk("XMP ", Array(secret.utf8))
            return Data(chunk("RIFF", Array("WEBP".utf8) + body))
        }
    }

    // A lossless 4 by 4 picture of one colour: the size less one in 14 bits each, then five one-symbol codes.
    private static let pixels: [UInt8] = [0x2F, 0x03, 0xC0, 0x00, 0x10, 0x07, 0x10, 0x11, 0x11, 0x88, 0x88, 0xFE, 0x07]

    private static func chunk(_ id: String, _ payload: [UInt8]) -> [UInt8] {
        Array(id.utf8) + (0 ..< 4).map { UInt8(truncatingIfNeeded: payload.count >> (8 * $0)) } + payload + [UInt8](repeating: 0, count: payload.count % 2)
    }

    private static func encoded(_ type: UTType, frames: Int) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, frames, nil))
        for shade in 0 ..< frames {
            let context = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(red: CGFloat(shade), green: 0.5, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        }
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
