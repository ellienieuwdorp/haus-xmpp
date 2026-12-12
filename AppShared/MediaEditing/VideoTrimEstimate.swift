import AVFoundation
import Foundation
import MessagingCore
import Observation

// What a trim of one video would send, from the same plan preparation uses. Preparation still has the last word: a
// selection that does not fit is offered shorter after Done, as a whole video is.
struct VideoTrimEstimate: Equatable, Sendable {
    let source: VideoSizePlan.Source
    let limit: Int

    // The shortest selection the trim handles allow.
    static let shortest = 0.5

    enum Outcome: Equatable {
        case fits(bytes: Int)
        case tooLong(seconds: Int)
        case tooLarge
    }

    func outcome(seconds: Double) -> Outcome {
        var trimmed = source
        trimmed.seconds = max(seconds, 0.001)
        switch VideoSizePlan.plan(trimmed, limit: limit) {
        case .encode(let plan): return .fits(bytes: min(plan.plannedBytes, limit))
        case .tooLong(let seconds): return .tooLong(seconds: seconds)
        case .tooLarge: return .tooLarge
        }
    }

    func label(seconds: Double) -> String {
        switch outcome(seconds: seconds) {
        case .fits(let bytes): "About \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
        case .tooLong(let fitting): "Only the first \(MediaDuration.label(Double(fitting))) fits"
        case .tooLarge: "Too large to send"
        }
    }

    static func load(_ asset: AVAsset, limit: Int) async throws -> (estimate: VideoTrimEstimate, duration: Double) {
        let source = try await VideoTranscoder.source(of: asset, range: nil)
        return (VideoTrimEstimate(source: source, limit: limit), source.seconds)
    }

    // A selection covering the whole clip, to within a frame at each end, is no edit at all.
    static func edit(_ trim: VideoTrim, duration: Double) -> MediaEdit? {
        trim.start <= 0.04 && trim.end >= duration - 0.04 ? nil : .video(trim)
    }
}

// One trim session on either platform: the clip, its length, what a selection would send, and undo steps.
@MainActor @Observable final class VideoEditSession {
    let asset: AVAsset
    let duration: Double
    let estimate: VideoTrimEstimate
    private(set) var trim: VideoTrim
    private var history: [VideoTrim] = []

    init(asset: AVAsset, duration: Double, estimate: VideoTrimEstimate, trim: VideoTrim?) {
        self.asset = asset
        self.duration = duration
        self.estimate = estimate
        self.trim = trim.map { VideoTrim(start: max(0, $0.start), end: min(duration, $0.end)) } ?? VideoTrim(start: 0, end: duration)
    }

    static func load(_ source: MediaSource, trim: VideoTrim?, limit: Int) async throws -> VideoEditSession {
        let asset = try await source.videoAsset(limit: limit)
        let loaded = try await VideoTrimEstimate.load(asset, limit: limit)
        return VideoEditSession(asset: asset, duration: loaded.duration, estimate: loaded.estimate, trim: trim)
    }

    var seconds: Double { trim.end - trim.start }
    var canUndo: Bool { !history.isEmpty }
    var result: MediaEdit? { VideoTrimEstimate.edit(trim, duration: duration) }

    // `before` is the selection when the gesture began, so one drag is one undo step.
    func setTrim(_ next: VideoTrim, from before: VideoTrim? = nil) {
        if let before, before != next { history.append(before) }
        trim = next
    }

    func undo() {
        guard let last = history.popLast() else { return }
        trim = last
    }

    // Moves one end by `delta` seconds, keeping the shortest selection the handles allow.
    func moved(_ end: VideoTrim.End, by delta: Double, from base: VideoTrim) -> VideoTrim {
        switch end {
        case .start: VideoTrim(start: min(max(0, base.start + delta), base.end - VideoTrimEstimate.shortest), end: base.end)
        case .end: VideoTrim(start: base.start, end: max(min(duration, base.end + delta), base.start + VideoTrimEstimate.shortest))
        }
    }
}
