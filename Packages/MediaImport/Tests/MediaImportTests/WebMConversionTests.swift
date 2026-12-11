import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import MediaImport

// The fixtures are a second of 96x64 at 10 fps with Opus or Vorbis, unless named otherwise.
struct WebMConversionTests {
    private static let frame = 0.1

    @Test(arguments: ["vp8-opus.webm", "av1-opus.webm", "vp9-vorbis.mkv", "recorder.webm"])
    func aWebMBecomesAnH264AndAACCopyOfTheSameLength(_ name: String) async throws {
        let source = try WebMSource(url: try fixtureURL(name))
        let output = try await Converted(source)

        let video = try #require(try await output.asset.loadTracks(withMediaType: .video).first)
        let (size, formats) = try await video.load(.naturalSize, .formatDescriptions)
        #expect(formats.first?.mediaSubType == .h264)
        #expect(size == CGSize(width: 96, height: 64))
        let seconds = try #require(source.seconds)
        #expect(abs(try await output.asset.load(.duration).seconds - seconds) <= Self.frame)
        #expect(abs(output.result.seconds - seconds) <= Self.frame)
        #expect(!output.result.isCut)
        let audio = try #require(try await output.asset.loadTracks(withMediaType: .audio).first)
        #expect(try await audio.load(.formatDescriptions).first?.mediaSubType == .mpeg4AAC)
    }

    @Test func aTenBitSourceStaysTenBitInHEVCWithItsColourTags() async throws {
        let output = try await Converted(try WebMSource(url: try fixtureURL("vp9-10bit.webm")))

        let video = try #require(try await output.asset.loadTracks(withMediaType: .video).first)
        let format = try #require(try await video.load(.formatDescriptions).first)
        #expect(format.mediaSubType == .hevc)
        #expect(format.extensions[.bitsPerComponent] == .number(10))
        #expect(format.extensions[.colorPrimaries] == .string(kCVImageBufferColorPrimaries_ITU_R_2020 as String))
        #expect(format.extensions[.transferFunction]
            == .string(kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String))
        #expect(try await output.asset.loadTracks(withMediaType: .audio).isEmpty)
    }

    @Test func aLengthCapStopsTheCopyAndSaysSo() async throws {
        let source = try WebMSource(url: try fixtureURL("vp8-opus.webm"))
        let output = try await Converted(source, maximumSeconds: 0.5)

        #expect(output.result.isCut)
        #expect(abs(output.result.seconds - 0.5) <= Self.frame)
        #expect(abs(try await output.asset.load(.duration).seconds - 0.5) <= Self.frame)
        #expect(try #require(source.seconds) > 1)
    }

    enum Stop: CaseIterable { case cancelled, deadline }

    @Test(arguments: Stop.allCases)
    func stoppingPartWayDeletesTheCopy(_ stop: Stop) async throws {
        let source = try WebMSource(url: try fixtureURL("vp9-vorbis.mkv"))
        let output = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
        let started = Started()
        let task = Task {
            try await WebMConversion.convert(source, to: output, deadline: .seconds(60),
                                             clock: TestClock(firesAtOnce: stop == .deadline)) { _ in started.signal() }
        }
        if stop == .cancelled {
            await started.wait()
            task.cancel()
        }
        let result = await task.result
        switch stop {
        case .cancelled: #expect(throws: CancellationError.self) { try result.get() }
        case .deadline: #expect(throws: MediaImportError.timedOut) { try result.get() }
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test func aCodecWithoutADecoderIsNamed() throws {
        #expect(throws: MediaImportError.unsupportedCodec("V_MPEG4/ISO/AVC")) {
            try WebMSource(url: try fixtureURL("h264.mkv"))
        }
    }

    @Test func theCopyKeepsTheDisplayAspectAndAShortEdgeOf1080AtMost() {
        #expect(WebMSource.outputSize(width: 720, height: 576, displayWidth: 16, displayHeight: 9) == (1024, 576))
        #expect(WebMSource.outputSize(width: 3840, height: 2160, displayWidth: nil, displayHeight: nil) == (1920, 1080))
        #expect(WebMSource.outputSize(width: 2160, height: 3840, displayWidth: 2160, displayHeight: 3840) == (1080, 1920))
    }
}

private func fixtureURL(_ name: String) throws -> URL {
    try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
}

// A converted copy in the temporary folder, deleted when the test ends.
private final class Converted {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
    let result: WebMConversion.Output
    let asset: AVURLAsset

    init(_ source: WebMSource, maximumSeconds: Double? = nil) async throws {
        result = try await WebMConversion.convert(source, to: url, maximumSeconds: maximumSeconds, deadline: .seconds(60),
                                                  clock: TestClock(firesAtOnce: false))
        asset = AVURLAsset(url: url)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

// A deadline that has passed already, or one that never comes and only ends with its task.
private struct TestClock: Clock {
    struct Instant: InstantProtocol {
        let offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    let firesAtOnce: Bool
    var now: Instant { Instant(offset: .zero) }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        guard !firesAtOnce else { return }
        let (never, continuation) = AsyncStream<Never>.makeStream()
        for await _ in never {
            // Nothing is ever yielded; the loop ends when the task is cancelled.
        }
        continuation.finish()
        try Task.checkCancellation()
    }
}

// Resumes a waiter once the conversion reports its first progress.
private final class Started: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() { (stream, continuation) = AsyncStream.makeStream() }

    func signal() { continuation.yield() }

    func wait() async {
        for await _ in stream { return }
    }
}
