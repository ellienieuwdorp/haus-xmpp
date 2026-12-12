import AVFoundation
import MessagingCore
import XCTest
@testable import HausXMPP

final class WebMAttachmentTests: XCTestCase {
    func testAWebMOfNoKnownTypeIsConvertedOnceAndSentAsMP4() async throws {
        let source = try MediaSourceStore.shared.keep(copyOf: try fixture("vp8-opus", "webm"), kind: .file, name: "clip.webm")
        XCTAssertEqual(source.kind, .video)
        let progress = source.conversionProgress()
        async let first = source.videoAsset(limit: 100 << 20)
        async let second = source.videoAsset(limit: 100 << 20)
        let assets = try await [first, second].compactMap { $0 as? AVURLAsset }
        XCTAssertEqual(assets.count, 2)
        XCTAssertEqual(assets[0].url, assets[1].url, "both callers share one conversion")
        var reports = 0
        for await _ in progress { reports += 1 }
        XCTAssertGreaterThan(reports, 0, "the conversion reported progress and then ended its stream")

        let prepared = try await AttachmentPreparer.prepare(source, edit: nil, limit: 100 << 20)
        XCTAssertEqual([prepared.name, prepared.mediaType], ["clip.mp4", "video/mp4"])
        let copy = assets[0].url
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        source.discard()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    func testSendingAtTheEditingCopysRateKeepsItsFrameTimes() async throws {
        let source = try MediaSourceStore.shared.keep(copyOf: try fixture("vp8-opus", "webm"), kind: .video, name: "clip.webm")
        defer { source.discard() }
        let asset = try await source.videoAsset(limit: 100 << 20)
        let shape = try await VideoTranscoder.source(of: asset, range: nil)
        guard case .encode(let plan) = VideoSizePlan.plan(shape, limit: 100 << 20) else { return XCTFail("expected the clip to fit") }
        let composition = try await VideoTranscoder.composition(for: asset, plan: plan)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(composition.sourceTrackIDForFrameTiming, try XCTUnwrap(tracks.first).trackID)
    }

    func testAMatroskaWithoutADecoderGoesAsTheFileItIs() async throws {
        let file = try fixture("h264", "mkv")
        let prepared = try await AttachmentPreparer.prepare(fileURL: file, name: "h264.mkv", type: nil, limit: 100 << 20)
        XCTAssertEqual(prepared.name, "h264.mkv")
        XCTAssertEqual(prepared.data, try Data(contentsOf: file))
    }

    private func fixture(_ name: String, _ ext: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext))
    }
}
