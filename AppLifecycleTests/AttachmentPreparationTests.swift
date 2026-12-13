import ImageIO
import MessagingCore
import UniformTypeIdentifiers
import XCTest
@testable import HausXMPP

@MainActor final class AttachmentPreparationTests: XCTestCase {
    func testAPhotoStepsDownUntilItFits() throws {
        // The long side crosses the resize threshold. A narrow strip keeps every JPEG pass small.
        let jpeg = try XCTUnwrap(noisyJPEG(width: 2200, height: 384))
        let noise = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let full = try AttachmentPreparer.prepareImage(noise, name: "IMG_1.HEIC", limit: .max)
        XCTAssertEqual(full.width, 2048)
        let squeezed = try AttachmentPreparer.prepareImage(noise, name: "IMG_1.HEIC", limit: full.data.count / 2)
        XCTAssertLessThanOrEqual(squeezed.data.count, full.data.count / 2)
        XCTAssertLessThan(try XCTUnwrap(squeezed.width), 2048, "quality alone was not enough")
        XCTAssertEqual(squeezed.name, "IMG_1.jpg")
        XCTAssertThrowsError(try AttachmentPreparer.prepareImage(noise, name: "IMG_1.HEIC", limit: 1_000)) { error in
            XCTAssertEqual(error as? AttachmentPreparer.Failure, .tooLarge(limit: 1_000))
        }
    }

    func testAnAnimationGoesOutMovingOrAsksBeforeItBecomesAStill() async throws {
        let gif = try XCTUnwrap(DemoMedia.animationGIF())
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".gif")
        try gif.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let moving = try await AttachmentPreparer.prepare(fileURL: file, name: "party.gif", type: .gif, limit: gif.count)
        XCTAssertEqual([moving.name, moving.mediaType], ["party.gif", "image/gif"])
        let frames = AnimatedImageFrames(file: file)
        let count = await frames.count, delay = await frames.frame(1)?.delay
        XCTAssertEqual(count, DemoMedia.animationFrames)
        XCTAssertEqual(delay, .milliseconds(100))

        let source = try MediaSourceStore.shared.keep(copyOf: file, kind: .image, name: "party")
        let original = PickedOriginal(source)
        var offered: Int?
        do { _ = try await original.prepare(keepingFirst: nil, limit: moving.data.count - 1) }
        catch AttachmentPreparer.Failure.tooLong(let seconds) { offered = seconds }
        XCTAssertEqual(AttachmentPreparer.Shortening(seconds: try XCTUnwrap(offered)).confirmation, "Send Photo")
        let still = try await original.prepare(keepingFirst: offered, limit: moving.data.count - 1)
        XCTAssertEqual([still.prepared.name, still.prepared.mediaType], ["party.jpg", "image/jpeg"])
        XCTAssertNotNil(still.source, "a still can be edited")
    }

    func testTheOfferToShortenSaysHowMuchIsSent() {
        XCTAssertFalse(AttachmentPreparer.Failure.tooLarge(limit: 10 << 20).localizedDescription.contains("server"))
        let shortening = AttachmentPreparer.Shortening(seconds: 220)
        XCTAssertEqual(shortening.message, "This video is too long to send at an acceptable quality. Send the first 3:40?")
        XCTAssertEqual(shortening.confirmation, "Send First 3:40")
    }
}

func noisyJPEG(width: Int, height: Int) -> Data? {
    guard let provider = CGDataProvider(data: Data(noiseBytes(width * height * 4)) as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
    return AttachmentPreparer.jpegData(image, quality: 1)
}

// A fixed xorshift sequence: fast enough for megabytes in a Debug build, and the same photo every run.
private func noiseBytes(_ count: Int) -> [UInt8] {
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    var bytes = [UInt8](repeating: 0, count: count)
    bytes.withUnsafeMutableBytes { raw in
        let words = raw.bindMemory(to: UInt64.self)
        for index in words.indices {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            words[index] = state
        }
    }
    return bytes
}
