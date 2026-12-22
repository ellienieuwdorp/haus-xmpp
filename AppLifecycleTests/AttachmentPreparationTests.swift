import AVFoundation
import ImageIO
import MessagingCore
import UniformTypeIdentifiers
import XCTest
@testable import HausXMPP

@MainActor final class AttachmentPreparationTests: XCTestCase {
    func testEvenlySpreadFramesAreAllSentAtTheirOwnTimes() async throws {
        // Milliseconds, as WebM has them: a fixed grid at the clip's own rate loses many of these.
        let times = (0..<90).map { (Double($0) * 1001 / 60).rounded() / 1000 }
        let clip = try await clip(times.map { ($0, 120) })
        defer { try? FileManager.default.removeItem(at: clip) }
        let sent = try await AttachmentPreparer.prepareVideo(clip, name: "clip.mov", limit: 10 << 20)
        let shown = try await pictures(in: sent.data).map(\.seconds)
        XCTAssertEqual(shown.count, times.count)
        XCTAssertLessThan(try XCTUnwrap(zip(shown, times).map { abs($0 - $1) }.max()), 0.002)
    }

    func testAMostlyStillClipAndACompositionAreResampled() async throws {
        let clip = try await clip((0..<60).map { (Double($0) / 60, 120) } + (1..<20).map { (Double($0), 120) })
        defer { try? FileManager.default.removeItem(at: clip) }
        let asset = AVURLAsset(url: clip)
        let source = try await VideoTranscoder.source(of: asset, range: nil)
        XCTAssertEqual(source.busiestSecond, 60)
        guard case .encode(let plan) = VideoSizePlan.plan(source, limit: 10 << 20) else { return XCTFail("expected the clip to fit") }
        XCTAssertFalse(plan.preservesFrameTiming)
        let trimmed = try await VideoTranscoder.source(of: asset, range: VideoTrim(start: 0, end: 1).range)
        XCTAssertEqual([trimmed.frameRate, Double(trimmed.videoBitRate ?? 0)], [source.frameRate, Double(source.videoBitRate ?? 0)],
                       "a trim is planned with the numbers its screen showed")

        let slowMotion = try await Self.composed(clip)
        XCTAssertGreaterThan(slowMotion.frameRate, 0)
        XCTAssertNil(slowMotion.busiestSecond)
    }

    // Dark frames until 1 s and light ones from 4 s on: a trim opens on the picture on screen where it starts.
    func testATrimBetweenTwoFramesOpensOnTheOneBeforeIt() async throws {
        let clip = try await clip((0...30).map { (Double($0) / 30, 80) } + (0...60).map { (4 + Double($0) / 30, 200) })
        let output = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
        defer { for file in [clip, output] { try? FileManager.default.removeItem(at: file) } }
        for (start, end, later) in [(2.5, 5.0, true), (2, 3.5, false), (1.1, 5.9, true)] {
            let range = VideoTrim(start: start, end: end).range
            var source = try await VideoTranscoder.source(of: AVURLAsset(url: clip), range: range)
            source.busiestSecond = 1
            guard case .encode(let plan) = VideoSizePlan.plan(source, limit: 10 << 20) else { return XCTFail("expected the clip to fit") }
            XCTAssertTrue(plan.preservesFrameTiming)
            try? FileManager.default.removeItem(at: output)
            try await VideoTranscoder.transcode(AVURLAsset(url: clip), plan: plan, range: range, to: output, deadline: .seconds(30))
            let shown = try await pictures(in: Data(contentsOf: output))
            XCTAssertEqual(shown.first?.seconds, 0, "\(start) to \(end)")
            XCTAssertEqual(Double(try XCTUnwrap(shown.first).level), 80, accuracy: 12, "\(start) to \(end)")
            XCTAssertEqual(shown.count > 1, later, "\(start) to \(end)")
            if later { XCTAssertEqual(shown[1].seconds, 4 - start, accuracy: 0.002) }
        }
    }

    // Slow motion arrives from the photo library as a composition.
    private nonisolated static func composed(_ clip: URL) async throws -> VideoSizePlan.Source {
        let asset = AVURLAsset(url: clip), composition = AVMutableComposition()
        try await composition.insertTimeRange(CMTimeRange(start: .zero, duration: asset.load(.duration)), of: asset, at: .zero)
        return try await VideoTranscoder.source(of: composition, range: nil)
    }

    // A grey clip whose frames show at `seconds` with that luma.
    private func clip(_ frames: [(seconds: Double, level: UInt8)]) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 120,
        ])
        input.mediaTimeScale = 60_000
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in frames {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, 160, 120, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &made)
            let buffer = try XCTUnwrap(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            for (plane, value) in [(0, Int32(frame.level)), (1, 128)] {
                memset(CVPixelBufferGetBaseAddressOfPlane(buffer, plane), value,
                       CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !input.isReadyForMoreMediaData { await Task.yield() }
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(seconds: frame.seconds, preferredTimescale: 60_000)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        return url
    }

    private func pictures(in video: Data) async throws -> [(seconds: Double, level: UInt8)] {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
        try video.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url), reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try await asset.loadTracks(withMediaType: .video)[0], outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var shown: [(Double, UInt8)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
            shown.append((sample.presentationTimeStamp.seconds, luma.load(fromByteOffset: 0, as: UInt8.self)))
        }
        return shown
    }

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
