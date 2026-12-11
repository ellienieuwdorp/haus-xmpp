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
        let cap = lengthCap(shape, limit: limit)
        let output = url.deletingLastPathComponent().appending(path: UUID().uuidString + ".mp4")
        let seconds = [source.seconds, cap].compactMap(\.self).min() ?? 600
        let converted: WebMConversion.Output
        do {
            converted = try await WebMConversion.convert(
                source, to: output, maximumSeconds: cap, deadline: .seconds(60) + .seconds(seconds * 4),
                clock: ContinuousClock(), progress: progress)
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

    // Past the longest stretch any rung of VideoSizePlan sends whole, a "Send first m:ss" offer comes anyway, so the
    // rest is never converted. Nil when the whole original may be sent.
    static func lengthCap(_ shape: VideoSizePlan.Source, limit: Int) -> Double? {
        guard shape.seconds > 0, !sends(shape, seconds: shape.seconds, limit: limit) else { return nil }
        var low = 0.0, high = shape.seconds
        while high - low > 0.5 {
            let middle = (low + high) / 2
            if sends(shape, seconds: middle, limit: limit) { low = middle } else { high = middle }
        }
        // The margin covers a frame rate guessed from the first frames.
        return min(shape.seconds, high + 2)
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
