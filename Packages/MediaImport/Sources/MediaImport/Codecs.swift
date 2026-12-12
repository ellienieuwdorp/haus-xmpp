import Foundation

// A Matroska video CodecID this package decodes in software.
enum VideoCodec: Equatable {
    case vp8, vp9, av1

    init(codecID: String) throws(MediaImportError) {
        switch codecID {
        case "V_VP8": self = .vp8
        case "V_VP9": self = .vp9
        case "V_AV1": self = .av1
        default: throw .unsupportedCodec(codecID)
        }
    }
}

// A Matroska audio CodecID this package decodes.
enum AudioCodec: Equatable {
    case opus, vorbis

    init(codecID: String) throws(MediaImportError) {
        switch codecID {
        case "A_OPUS": self = .opus
        case "A_VORBIS": self = .vorbis
        default: throw .unsupportedCodec(codecID)
        }
    }
}
