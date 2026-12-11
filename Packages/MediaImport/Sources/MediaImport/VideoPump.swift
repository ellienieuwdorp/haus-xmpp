import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import WebMDemux

// Decodes the video track and appends its pictures, scaled to the copy's size, at most 60 a second.
// Unchecked: the conversion's task group runs it in one child task and touches it nowhere else.
final class VideoPump: Pump, @unchecked Sendable {
    private let source: WebMSource
    private let limit: Int64?
    private let total: Double?
    private let progress: @Sendable (Double) -> Void
    private let input: WriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor

    init(source: WebMSource, limit: Int64?, total: Double?, progress: @escaping @Sendable (Double) -> Void,
         input: WriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor) {
        self.source = source; self.limit = limit; self.total = total; self.progress = progress
        self.input = input; self.adaptor = adaptor
    }

    func run() async throws -> PumpEnd {
        let reader = try WebMReader(url: source.url)
        let track = source.video
        let decoder = try VideoDecoder(codec: source.videoCodec, codecPrivate: track.codecPrivate,
                                       containerColour: VideoColour(track.video?.colour))
        let scaler = try Scaler(width: source.width, height: source.height, deep: source.isHighBitDepth)
        var state = State()
        var isCut = false
        while let frame = try reader.nextFrame() {
            try Task.checkCancellation()
            guard frame.trackNumber == track.number else { continue }
            let time = frame.timestamp - source.start
            if let limit, time >= limit { isCut = true; break }
            let length = frame.duration ?? track.defaultDuration.map(Int64.init) ?? 0
            state.packetEnd = max(state.packetEnd, time + length)
            for picture in try decoder.decode(frame.data, presentationTime: CMTime(value: time, timescale: 1_000_000_000)) {
                try await append(picture, scaler: scaler, state: &state)
            }
        }
        for picture in try decoder.drain() {
            try await append(picture, scaler: scaler, state: &state)
        }
        input.input.markAsFinished()
        // A last frame without a duration lasts as long as the one before it.
        var end = max(state.packetEnd, state.lastTime + state.lastGap)
        if let limit { end = min(end, limit) }
        return PumpEnd(end: CMTime(value: end, timescale: 1_000_000_000), isCut: isCut)
    }

    private struct State {
        var packetEnd: Int64 = 0
        var lastTime: Int64 = 0
        var lastGap: Int64 = 0
        var lastSlot: Int64 = -1
    }

    private func append(_ picture: DecodedVideoFrame, scaler: Scaler, state: inout State) async throws {
        try Task.checkCancellation()
        let time = picture.presentationTime
        guard time.isNumeric, time.value >= 0 else { return }
        let nanoseconds = time.convertScale(1_000_000_000, method: .roundHalfAwayFromZero).value
        if let limit, nanoseconds >= limit { return }
        // One picture per sixtieth of a second, the first that falls in it; faster sources drop the rest. The quarter
        // slot of slack keeps 60 fps whose times Matroska rounded to the millisecond.
        let slot = Int64((Double(nanoseconds) * WebMSource.maximumFrameRate / 1e9 + 0.25).rounded(.down))
        guard slot > state.lastSlot else { return }
        state.lastSlot = slot
        if state.lastTime < nanoseconds { state.lastGap = nanoseconds - state.lastTime }
        state.lastTime = nanoseconds
        let buffer = try await scaler.fit(picture.pixelBuffer)
        try await input.ready()
        try input.appended(adaptor.append(buffer, withPresentationTime: time))
        if let total, total > 0 { progress(min(1, Double(nanoseconds) / 1e9 / total)) }
    }
}

// Copies pictures into a pool of the copy's size in video range, keeping their colour tags. The writer queues far more
// frames than its encoder needs before it stops taking them, so the pool's cap is what bounds the frames in flight.
private final class Scaler {
    static let inFlight = 3

    private let width: Int
    private let height: Int
    private let format: OSType
    private let session: VTPixelTransferSession
    private let pool: CVPixelBufferPool

    init(width: Int, height: Int, deep: Bool) throws {
        self.width = width
        self.height = height
        format = deep ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var session: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr, let session else {
            throw MediaImportError.undecodable
        }
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
        self.session = session
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: format,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess, let pool else {
            throw MediaImportError.undecodable
        }
        self.pool = pool
    }

    deinit { VTPixelTransferSessionInvalidate(session) }

    func fit(_ picture: CVPixelBuffer) async throws -> CVPixelBuffer {
        let made = try await nextBuffer()
        // The same tags on both sides, so the transfer scales and changes range without converting colour.
        CVBufferPropagateAttachments(picture, made)
        guard VTPixelTransferSessionTransferImage(session, from: picture, to: made) == noErr else {
            throw MediaImportError.undecodable
        }
        return made
    }

    // The encoder returns a buffer within a frame's encoding time, so a short poll costs little.
    private func nextBuffer() async throws -> CVPixelBuffer {
        let threshold = [kCVPixelBufferPoolAllocationThresholdKey: Self.inFlight] as CFDictionary
        while true {
            var made: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, threshold, &made)
            if status == kCVReturnSuccess, let made { return made }
            guard status == kCVReturnWouldExceedAllocationThreshold else { throw MediaImportError.undecodable }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}
