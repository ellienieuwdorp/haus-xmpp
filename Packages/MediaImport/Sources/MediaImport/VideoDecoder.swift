import CoreMedia
import Foundation

struct DecodedVideoFrame {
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

final class VideoDecoder {
    // libvpx and dav1d split each frame by tiles and rows; past four threads few streams have the tiles to use more.
    static var defaultThreadCount: Int { min(ProcessInfo.processInfo.activeProcessorCount, 4) }

    private let backend: any VideoBackend
    private let containerColour: VideoColour?
    private let maker = PixelBufferMaker()
    private var times: [Int64: CMTime] = [:]
    private var nextToken: Int64 = 1

    // `containerColour` is Matroska's Colour element, used where the bitstream leaves colour unspecified.
    init(codec: VideoCodec, codecPrivate: Data?, containerColour: VideoColour? = nil,
         threadCount: Int = VideoDecoder.defaultThreadCount) throws(MediaImportError) {
        self.containerColour = containerColour
        switch codec {
        case .vp8, .vp9: backend = try VPXBackend(codec: codec, threadCount: threadCount)
        case .av1: backend = try Dav1dBackend(codecPrivate: codecPrivate, threadCount: threadCount)
        }
    }

    // The frames that became ready: none for a hidden frame or decoder delay, or ones from earlier calls.
    func decode(_ frame: Data, presentationTime: CMTime) throws(MediaImportError) -> [DecodedVideoFrame] {
        let token = nextToken
        nextToken += 1
        times[token] = presentationTime
        var frames: [DecodedVideoFrame] = []
        try backend.decode(frame, token: token) { (image, token) throws(MediaImportError) in
            frames.append(try self.frame(from: image, token: token))
        }
        return frames
    }

    func drain() throws(MediaImportError) -> [DecodedVideoFrame] {
        var frames: [DecodedVideoFrame] = []
        try backend.drain { (image, token) throws(MediaImportError) in
            frames.append(try self.frame(from: image, token: token))
        }
        times.removeAll()
        return frames
    }

    private func frame(from image: PlanarImage, token: Int64) throws(MediaImportError) -> DecodedVideoFrame {
        let time = times[token] ?? .invalid
        // Output follows input order, so data older than this picture produced nothing that is still to come.
        times = times.filter { $0.key > token }
        let colour = image.colour.resolved(container: containerColour, height: image.height)
        return DecodedVideoFrame(pixelBuffer: try maker.make(from: image, colour: colour), presentationTime: time,
                                 colour: colour)
    }
}
