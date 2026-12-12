import CDav1d
import Foundation

// AV1 through dav1d. Frame threading (a delay above 1) is faster but keeps per-frame state for every frame in flight,
// 50 MB more at 1080p 10-bit, so frugal threading stays within each frame. Two frames deep converts 2160p 10-bit at
// four times real time; four deep adds 40 percent for 230 MB more.
final class Dav1dBackend: VideoBackend {
    // dav1d reports errors as negative errno values.
    private static let tryAgain = -EAGAIN
    private static let maxFramePixels: UInt32 = 4096 * 4096
    private static let pipelinedFrameDelay: Int32 = 2

    private var context: OpaquePointer?

    init(codecPrivate: Data?, threading: DecoderThreading) throws(MediaImportError) {
        var settings = Dav1dSettings()
        dav1d_default_settings(&settings)
        settings.n_threads = Int32(max(threading.threads, 1))
        settings.max_frame_delay = threading.isPipelined ? Self.pipelinedFrameDelay : 1
        settings.frame_size_limit = Self.maxFramePixels
        settings.all_layers = 0
        guard dav1d_open(&context, &settings) == 0, context != nil else { throw .undecodable }
        // An av1C record is four bytes of fields, then the sequence header OBU when the muxer kept one.
        if let codecPrivate, codecPrivate.count > 4, codecPrivate[codecPrivate.startIndex] == 0x81 {
            try decode(codecPrivate.dropFirst(4), token: 0) { _, _ in }
        }
    }

    deinit {
        dav1d_close(&context)
    }

    func decode(_ bytes: Data, token: Int64, emit: PictureSink) throws(MediaImportError) {
        guard !bytes.isEmpty else { return }
        var data = Dav1dData()
        guard let buffer = dav1d_data_create(&data, bytes.count) else { throw .undecodable }
        bytes.copyBytes(to: buffer, count: bytes.count)
        data.m.timestamp = token
        defer { if data.sz > 0 { dav1d_data_unref(&data) } }
        repeat {
            let sent = dav1d_send_data(context, &data)
            guard sent >= 0 || sent == Self.tryAgain else { throw .undecodable }
            _ = try takePicture(emit)
        } while data.sz > 0
    }

    func drain(emit: PictureSink) throws(MediaImportError) {
        var more = true
        while more { more = try takePicture(emit) }
    }

    private func takePicture(_ emit: PictureSink) throws(MediaImportError) -> Bool {
        var picture = Dav1dPicture()
        let result = dav1d_get_picture(context, &picture)
        if result == Self.tryAgain { return false }
        guard result == 0 else { throw .undecodable }
        defer { dav1d_picture_unref(&picture) }
        try emit(try planar(picture), picture.m.timestamp)
        return true
    }

    private func planar(_ picture: Dav1dPicture) throws(MediaImportError) -> PlanarImage {
        guard let luma = picture.data.0, let header = picture.seq_hdr?.pointee else { throw .undecodable }
        // Identity matrix means the planes hold G, B and R.
        guard header.mtrx != DAV1D_MC_IDENTITY else { throw .unsupportedCodec("V_AV1 RGB") }
        let layout = picture.p.layout
        let monochrome = layout == DAV1D_PIXEL_LAYOUT_I400
        return PlanarImage(
            width: Int(picture.p.w), height: Int(picture.p.h), bitDepth: Int(picture.p.bpc),
            chromaShiftX: layout == DAV1D_PIXEL_LAYOUT_I444 ? 0 : 1,
            chromaShiftY: layout == DAV1D_PIXEL_LAYOUT_I420 || monochrome ? 1 : 0,
            luma: UnsafeRawPointer(luma), lumaStride: picture.stride.0,
            cb: monochrome ? nil : picture.data.1.map(UnsafeRawPointer.init),
            cr: monochrome ? nil : picture.data.2.map(UnsafeRawPointer.init),
            chromaStride: picture.stride.1,
            colour: VideoColour(primaries: Int(header.pri.rawValue), transfer: Int(header.trc.rawValue),
                                matrix: Int(header.mtrx.rawValue), fullRange: header.color_range != 0))
    }
}
