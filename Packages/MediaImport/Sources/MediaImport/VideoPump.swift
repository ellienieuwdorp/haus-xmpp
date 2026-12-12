import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import WebMDemux

// Decodes the video track and appends its pictures, scaled to the copy's size, at most `frameRate` a second, decoding
// in a child task apart from scaling and appending so the decoder never waits for the scaler. Unchecked: of the two
// child tasks only the decoding one touches the timing fields, which `run` reads once both have ended.
final class VideoPump: Pump, @unchecked Sendable {
    // Pictures decoded ahead of the one being scaled. One keeps the decoder busy; two were no faster and held up to
    // 15 MB more at 1080p.
    static let decodedAhead = 1

    private let source: WebMSource
    private let limit: Int64?
    private let total: Double?
    private let frameRate: Double
    private let threading: DecoderThreading
    private let progress: @Sendable (Double) -> Void
    private let input: WriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var packetEnd: Int64 = 0
    private var lastTime: Int64 = 0
    private var lastGap: Int64 = 0
    private var lastSlot: Int64 = -1

    init(source: WebMSource, limit: Int64?, total: Double?, frameRate: Double, threading: DecoderThreading,
         progress: @escaping @Sendable (Double) -> Void, input: WriterInput,
         adaptor: AVAssetWriterInputPixelBufferAdaptor) {
        self.source = source; self.limit = limit; self.total = total; self.frameRate = frameRate
        self.threading = threading; self.progress = progress; self.input = input; self.adaptor = adaptor
    }

    func run() async throws -> PumpEnd {
        let channel = PictureChannel(capacity: Self.decodedAhead)
        let isCut = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                defer { channel.finish() }
                return try await self.decode(into: channel)
            }
            group.addTask {
                defer { channel.close() }
                try await self.write(from: channel)
                return false
            }
            var isCut = false
            for try await cut in group { isCut = isCut || cut }
            return isCut
        }
        input.input.markAsFinished()
        // A last frame without a duration lasts as long as the one before it.
        var end = max(packetEnd, lastTime + lastGap)
        if let limit { end = min(end, limit) }
        return PumpEnd(end: CMTime(value: end, timescale: 1_000_000_000), isCut: isCut)
    }

    // True when the length cap stopped it.
    private func decode(into channel: PictureChannel) async throws -> Bool {
        let reader = try WebMReader(url: source.url)
        let track = source.video
        let decoder = try VideoDecoder(codec: source.videoCodec, codecPrivate: track.codecPrivate,
                                       containerColour: VideoColour(track.video?.colour), threading: threading)
        var isCut = false
        while let frame = try reader.nextFrame() {
            try Task.checkCancellation()
            guard frame.trackNumber == track.number else { continue }
            let time = frame.timestamp - source.start
            if let limit, time >= limit { isCut = true; break }
            let length = frame.duration ?? track.defaultDuration.map(Int64.init) ?? 0
            packetEnd = max(packetEnd, time + length)
            let pictures = try decoder.decode(frame.data, presentationTime: CMTime(value: time, timescale: 1_000_000_000),
                                              keep: admit)
            for picture in pictures where await !channel.send(picture) { throw CancellationError() }
        }
        for picture in try decoder.drain(keep: admit) where await !channel.send(picture) { throw CancellationError() }
        return isCut
    }

    private func write(from channel: PictureChannel) async throws {
        let scaler = try Scaler(width: source.width, height: source.height, deep: source.isHighBitDepth)
        while let picture = await channel.next() {
            try Task.checkCancellation()
            let time = picture.presentationTime
            let buffer = try await scaler.fit(picture.pixelBuffer)
            try await input.ready()
            try input.appended(adaptor.append(buffer, withPresentationTime: time))
            if let total, total > 0 { progress(min(1, time.seconds / total)) }
        }
    }

    // One picture per slot of 1 / `frameRate` seconds, the first that falls in it; faster sources drop the rest
    // before they are copied. The quarter slot of slack keeps every picture of a source at the rate whose times
    // Matroska rounded to the millisecond, or a recorder stamped unevenly.
    private func admit(_ time: CMTime) -> Bool {
        guard time.isNumeric, time.value >= 0 else { return false }
        let nanoseconds = time.convertScale(1_000_000_000, method: .roundHalfAwayFromZero).value
        if let limit, nanoseconds >= limit { return false }
        let slot = Int64((Double(nanoseconds) * frameRate / 1e9 + 0.25).rounded(.down))
        guard slot > lastSlot else { return false }
        lastSlot = slot
        if lastTime < nanoseconds { lastGap = nanoseconds - lastTime }
        lastTime = nanoseconds
        return true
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
