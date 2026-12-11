import Foundation

/// Why a video AVFoundation cannot open could not be converted into one it can.
public enum MediaImportError: Error, Equatable, Sendable {
    /// No video or audio codec in the file has a decoder here, named in the string.
    case unsupportedCodec(String)
    /// A decoder rejected the stream.
    case undecodable
}
