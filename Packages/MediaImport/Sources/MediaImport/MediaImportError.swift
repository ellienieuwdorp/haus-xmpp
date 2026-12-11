import Foundation

/// Why a video AVFoundation cannot open could not be converted into one it can.
public enum MediaImportError: Error, Equatable, Sendable {
    /// No video or audio codec in the file has a decoder here, named in the string.
    case unsupportedCodec(String)
    /// The file holds no enabled video track, as an audio-only WebM does.
    case noVideoTrack
    /// A decoder rejected the stream.
    case undecodable
    /// The conversion ran past its deadline.
    case timedOut
}
