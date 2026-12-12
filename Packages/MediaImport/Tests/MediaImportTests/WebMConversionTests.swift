import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import MediaImport

// The fixtures are a second of 96x64 at 10 fps with Opus or Vorbis, unless named otherwise.
struct WebMConversionTests {
    private static let frame = 0.1

    @Test(arguments: ["vp8-opus.webm", "av1-opus.webm", "vp9-vorbis.mkv", "recorder.webm"])
    func aWebMBecomesAnHEVCAndAACCopyOfTheSameLength(_ name: String) async throws {
        let source = try WebMSource(url: try fixtureURL(name))
        let output = try await Converted(source)

        let video = try #require(try await output.asset.loadTracks(withMediaType: .video).first)
        let (size, formats) = try await video.load(.naturalSize, .formatDescriptions)
        #expect(formats.first?.mediaSubType == .hevc)
        #expect(formats.first?.extensions[.bitsPerComponent] == .number(8))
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

    @Test func aFrameRateCapDropsPicturesAndKeepsTheLength() async throws {
        let source = try WebMSource(url: try fixtureURL("vp8-opus.webm"))
        let output = try await Converted(source, maximumFrameRate: 5)

        let video = try #require(try await output.asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: output.asset)
        let samples = AVAssetReaderTrackOutput(track: video, outputSettings: nil)
        reader.add(samples)
        #expect(reader.startReading())
        var times: [Double] = []
        while let sample = samples.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sample) > 0 { times.append(sample.presentationTimeStamp.seconds) }
        }
        #expect(times.count == 5)
        #expect(zip(times.dropFirst(), times).allSatisfy { abs($0 - $1 - 0.2) < 0.01 })
        let seconds = try #require(source.seconds)
        #expect(abs(output.result.seconds - seconds) <= Self.frame)
        #expect(abs(try await output.asset.load(.duration).seconds - seconds) <= Self.frame)
    }

    @Test func fasterSourcesKeepEveryNthPictureToStayEven() {
        #expect(abs(WebMConversion.pictureRate(60_000 / 1_001, cap: 30) - 30_000 / 1_001) < 1e-9)
        #expect(WebMConversion.pictureRate(144, cap: 60) == 48)
        #expect(WebMConversion.pictureRate(50, cap: 30) == 25)
        #expect(WebMConversion.pictureRate(60.06, cap: 60) == 60.06)
        #expect(WebMConversion.pictureRate(24, cap: 30) == 24)
        #expect(WebMConversion.pictureRate(nil, cap: 30) == 30)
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

    init(_ source: WebMSource, maximumSeconds: Double? = nil,
         maximumFrameRate: Double = WebMSource.maximumFrameRate) async throws {
        result = try await WebMConversion.convert(source, to: url, maximumSeconds: maximumSeconds,
                                                  maximumFrameRate: maximumFrameRate, deadline: .seconds(60),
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
