import CLibVPX
import Foundation

// `VP8` and `VP9` through libvpx. Decoding is synchronous: each call returns the frames its packet shows, none for a
// packet holding only a hidden frame, one per shown frame of a superframe.
final class VPXBackend: VideoBackend {
    private let codec: VideoCodec
    // libvpx keeps state behind this struct, so it lives at a fixed address.
    private let context: UnsafeMutablePointer<vpx_codec_ctx_t>

    init(codec: VideoCodec, threading: DecoderThreading) throws(MediaImportError) {
        self.codec = codec
        context = .allocate(capacity: 1)
        context.initialize(to: vpx_codec_ctx_t())
        var config = vpx_codec_dec_cfg_t(threads: UInt32(max(threading.threads, 1)), w: 0, h: 0)
        let interface = codec == .vp8 ? vpx_codec_vp8_dx() : vpx_codec_vp9_dx()
        guard vpx_codec_dec_init_ver(context, interface, &config, 0, VPX_DECODER_ABI_VERSION) == VPX_CODEC_OK else {
            context.deallocate()
            throw .undecodable
        }
        // Without row threading `VP9` uses one thread per tile column, four at 1080p. The setting takes effect at the
        // first frame.
        if codec == .vp9, threading.isPipelined,
           vpx_codec_control_VP9D_SET_ROW_MT(context, Int32(VP9D_SET_ROW_MT.rawValue), 1) != VPX_CODEC_OK {
            vpx_codec_destroy(context)
            context.deallocate()
            throw .undecodable
        }
    }

    deinit {
        vpx_codec_destroy(context)
        context.deallocate()
    }

    func decode(_ data: Data, token: Int64, emit: PictureSink) throws(MediaImportError) {
        // An empty buffer would ask libvpx to flush.
        guard !data.isEmpty else { return }
        let status = data.withUnsafeBytes { bytes in
            vpx_codec_decode(context, bytes.bindMemory(to: UInt8.self).baseAddress, UInt32(bytes.count),
                             UnsafeMutableRawPointer(bitPattern: Int(token)), 0)
        }
        guard status == VPX_CODEC_OK else { throw .undecodable }
        try collect(emit)
    }

    func drain(emit: PictureSink) throws(MediaImportError) {
        guard vpx_codec_decode(context, nil, 0, nil, 0) == VPX_CODEC_OK else { throw .undecodable }
        try collect(emit)
    }

    private func collect(_ emit: PictureSink) throws(MediaImportError) {
        var iterator: vpx_codec_iter_t?
        while let image = vpx_codec_get_frame(context, &iterator) {
            try emit(try planar(image.pointee), Int64(Int(bitPattern: image.pointee.user_priv)))
        }
    }

    private func planar(_ image: vpx_image_t) throws(MediaImportError) -> PlanarImage {
        guard let luma = image.planes.0, let cb = image.planes.1, let cr = image.planes.2 else { throw .undecodable }
        let deep = image.fmt.rawValue & UInt32(VPX_IMG_FMT_HIGHBITDEPTH) != 0
        return PlanarImage(
            width: Int(image.d_w), height: Int(image.d_h), bitDepth: deep ? Int(image.bit_depth) : 8,
            chromaShiftX: Int(image.x_chroma_shift), chromaShiftY: Int(image.y_chroma_shift),
            luma: UnsafeRawPointer(luma), lumaStride: Int(image.stride.0),
            cb: UnsafeRawPointer(cb), cr: UnsafeRawPointer(cr), chromaStride: Int(image.stride.1),
            colour: try colour(of: image))
    }

    // `VP8` is BT.601 studio range by definition. `VP9` signals only the matrix and range; primaries and transfer
    // come from the container or follow from the matrix.
    private func colour(of image: vpx_image_t) throws(MediaImportError) -> VideoColour {
        guard codec == .vp9 else { return VideoColour(matrix: 6, fullRange: false) }
        let matrix: Int? = switch image.cs {
        case VPX_CS_BT_601, VPX_CS_SMPTE_170: 6
        case VPX_CS_BT_709: 1
        case VPX_CS_SMPTE_240: 7
        case VPX_CS_BT_2020: 9
        case VPX_CS_SRGB: throw .unsupportedCodec("V_VP9 RGB")
        default: nil
        }
        return VideoColour(matrix: matrix, fullRange: image.range == VPX_CR_FULL_RANGE)
    }
}
