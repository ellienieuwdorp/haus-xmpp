import CoreMedia
import Foundation

// Unchecked: the pixel buffer is filled before the frame exists and only read after, by one task at a time.
struct DecodedVideoFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let presentationTime: CMTime
    let colour: VideoColour
}

// Each token comes back with the picture its data produced; pictures leave in presentation order.
protocol VideoBackend: AnyObject {
    func decode(_ data: Data, token: Int64, emit: PictureSink) throws(MediaImportError)
    func drain(emit: PictureSink) throws(MediaImportError)
}

typealias PictureSink = (PlanarImage, Int64) throws(MediaImportError) -> Void

/// How many threads the video decoders use, and whether they work on several rows or frames at once.
public struct DecoderThreading: Sendable, Equatable {
    let threads: Int
    // `VP9` row threading and dav1d frame threading: faster, with per-row or per-frame state for each one in flight.
    let isPipelined: Bool

    /// Four threads at most, each frame decoded by itself: what a share extension's memory allows.
    public static let frugal = DecoderThreading(threads: min(ProcessInfo.processInfo.activeProcessorCount, 4),
                                                isPipelined: false)
    /// Every active core, with rows and frames decoded side by side, for an app with memory to spare.
    public static let allCores = DecoderThreading(threads: ProcessInfo.processInfo.activeProcessorCount,
                                                  isPipelined: true)
    static let single = DecoderThreading(threads: 1, isPipelined: false)
}

final class VideoDecoder {
    private let backend: any VideoBackend
    private let containerColour: VideoColour?
    private let maker = PixelBufferMaker()
    private var times: [Int64: CMTime] = [:]
    private var nextToken: Int64 = 1

    // `containerColour` is Matroska's Colour element, used where the bitstream leaves colour unspecified.
    init(codec: VideoCodec, codecPrivate: Data?, containerColour: VideoColour? = nil,
         threading: DecoderThreading = .frugal) throws(MediaImportError) {
        self.containerColour = containerColour
        switch codec {
        case .vp8, .vp9: backend = try VPXBackend(codec: codec, threading: threading)
        case .av1: backend = try Dav1dBackend(codecPrivate: codecPrivate, threading: threading)
        }
    }

    // The frames that became ready: none for a hidden frame or decoder delay, or ones from earlier calls. A picture
    // whose time `keep` turns down is never copied out of the decoder.
    func decode(_ frame: Data, presentationTime: CMTime,
                keep: (CMTime) -> Bool = { _ in true }) throws(MediaImportError) -> [DecodedVideoFrame] {
        let token = nextToken
        nextToken += 1
        times[token] = presentationTime
        var frames: [DecodedVideoFrame] = []
        try backend.decode(frame, token: token) { (image, token) throws(MediaImportError) in
            if let frame = try self.frame(from: image, token: token, keep: keep) { frames.append(frame) }
        }
        return frames
    }

    func drain(keep: (CMTime) -> Bool = { _ in true }) throws(MediaImportError) -> [DecodedVideoFrame] {
        var frames: [DecodedVideoFrame] = []
        try backend.drain { (image, token) throws(MediaImportError) in
            if let frame = try self.frame(from: image, token: token, keep: keep) { frames.append(frame) }
        }
        times.removeAll()
        return frames
    }

    private func frame(from image: PlanarImage, token: Int64,
                       keep: (CMTime) -> Bool) throws(MediaImportError) -> DecodedVideoFrame? {
        let time = times[token] ?? .invalid
        // Output follows input order, so data older than this picture produced nothing that is still to come.
        times = times.filter { $0.key > token }
        guard keep(time) else { return nil }
        let colour = image.colour.resolved(container: containerColour, height: image.height)
        return DecodedVideoFrame(pixelBuffer: try maker.make(from: image, colour: colour), presentationTime: time,
                                 colour: colour)
    }
}
