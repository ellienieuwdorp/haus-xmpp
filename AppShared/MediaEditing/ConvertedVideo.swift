import AVFoundation
import Foundation
import MediaImport
import MessagingCore

// A WebM or Matroska original converted into an MP4 beside it, which AVFoundation reads for preview, trimming and the
// encode that is sent.
struct ConvertedVideo: Sendable {
    let url: URL
    let seconds: Double
    let shape: VideoSizePlan.Source
    let isCut: Bool

    // Decoding what a share extension may convert, on top of the encode every video there needs.
    static let extensionDecodingBudget = 48 << 20

    static func isMatroska(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == Data([0x1A, 0x45, 0xDF, 0xA3])
    }

    static func make(from url: URL, limit: Int, progress: @escaping @Sendable (Double) -> Void) async throws -> ConvertedVideo {
        let source: WebMSource
        do {
            source = try WebMSource(url: url)
        } catch MediaImportError.unsupportedCodec, MediaImportError.noVideoTrack {
            throw MediaSource.SendsAsFile()
        } catch {
            throw AttachmentPreparer.Failure.unreadable
        }
        #if os(iOS)
        // iOS ends an extension past its memory limit; the app has room to spare.
        if MediaEditRenderer.isExtension, source.decodingFootprint > extensionDecodingBudget {
            throw AttachmentPreparer.Failure.needsApp
        }
        #endif
        let shape = VideoSizePlan.Source(width: source.width, height: source.height, frameRate: source.frameRate ?? 0,
                                         seconds: source.seconds ?? 0, hasAudio: source.hasAudio)
        // Past what sends, a "Send first m:ss" offer comes anyway; the margin covers a frame rate guessed at the start.
        let longest = longestSent(shape, limit: limit)
        let cap = longest.map { min(shape.seconds, $0.fails + 2) }
        let output = url.deletingLastPathComponent().appending(path: UUID().uuidString + ".mp4")
        let seconds = [source.seconds, cap].compactMap(\.self).min() ?? 600
        let threading: DecoderThreading = MediaEditRenderer.isExtension ? .frugal : .allCores
        let converted: WebMConversion.Output
        do {
            converted = try await WebMConversion.convert(
                source, to: output, maximumSeconds: cap,
                maximumFrameRate: frameRate(shape, seconds: longest?.sends ?? shape.seconds, limit: limit),
                threading: threading, deadline: .seconds(60) + .seconds(seconds * 4), clock: ContinuousClock(),
                progress: progress)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AttachmentPreparer.Failure.unreadable
        }
        MediaSourceStore.protect(output)
        var full = shape
        full.seconds = max(shape.seconds, converted.seconds)
        return ConvertedVideo(url: output, seconds: converted.seconds, shape: full, isCut: converted.isCut)
    }

    // The longest start any rung sends whole and the shortest it does not, half a second apart; nil if all of it sends.
    private static func longestSent(_ shape: VideoSizePlan.Source, limit: Int) -> (sends: Double, fails: Double)? {
        guard shape.seconds > 0, !sends(shape, seconds: shape.seconds, limit: limit) else { return nil }
        var low = 0.0, high = shape.seconds
        while high - low > 0.5 {
            let middle = (low + high) / 2
            if sends(shape, seconds: middle, limit: limit) { low = middle } else { high = middle }
        }
        return (low, high)
    }

    // The rate VideoSizePlan sends `seconds` of the source at, so faster pictures are never converted; a trim of a long
    // 60 fps clip then sends at 30 too. Sixty when the source's rate is unknown or nothing sends.
    static func frameRate(_ shape: VideoSizePlan.Source, seconds: Double, limit: Int) -> Double {
        var converted = shape
        converted.seconds = seconds
        guard shape.frameRate > 0, case .encode(let plan) = VideoSizePlan.plan(converted, limit: limit) else {
            return WebMSource.maximumFrameRate
        }
        return plan.frameRate
    }

    private static func sends(_ shape: VideoSizePlan.Source, seconds: Double, limit: Int) -> Bool {
        var trial = shape
        trial.seconds = seconds
        if case .encode = VideoSizePlan.plan(trial, limit: limit) { return true }
        return false
    }

    // Sending a cut copy whole offers its start: what fits of the original, never more than the copy holds.
    func offeredSeconds(limit: Int) throws -> Int {
        let held = Int(seconds.rounded(.down))
        switch VideoSizePlan.plan(shape, limit: limit) {
        case .tooLong(let fitting): return min(fitting, held)
        case .encode: return held
        case .tooLarge: throw AttachmentPreparer.Failure.tooLarge(limit: limit)
        }
    }
}
