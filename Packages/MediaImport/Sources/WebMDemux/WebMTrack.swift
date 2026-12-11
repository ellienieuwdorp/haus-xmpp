import Foundation

/// One entry of the file's Tracks element. Times are in nanoseconds.
public struct WebMTrack: Sendable, Equatable {
    /// The Matroska TrackType: 1 is video, 2 is audio, anything else is `other`.
    public enum Kind: Sendable, Equatable {
        case video, audio, other
    }

    /// Video settings. Numeric fields keep the Matroska enumerations, for example AlphaMode 1 for an alpha channel.
    public struct Video: Sendable, Equatable {
        public let pixelWidth: UInt64
        public let pixelHeight: UInt64
        public let displayWidth: UInt64?
        public let displayHeight: UInt64?
        public let displayUnit: UInt64
        public let alphaMode: UInt64
        public let colour: Colour?
    }

    /// The Colour element, with ISO/IEC 23091-4 code points for matrix, transfer and primaries.
    public struct Colour: Sendable, Equatable {
        public let matrixCoefficients: UInt64?
        public let bitsPerChannel: UInt64?
        public let range: UInt64?
        public let transferCharacteristics: UInt64?
        public let primaries: UInt64?
    }

    /// Audio settings; `samplingFrequency` is 8000 and `channels` 1 when the file leaves them out.
    public struct Audio: Sendable, Equatable {
        public let samplingFrequency: Double
        public let outputSamplingFrequency: Double?
        public let channels: UInt64
        public let bitDepth: UInt64?
    }

    public let number: UInt64
    public let kind: Kind
    public let codecID: String
    public let codecPrivate: Data?
    public let codecDelay: UInt64
    public let seekPreRoll: UInt64
    public let defaultDuration: UInt64?
    public let isEnabled: Bool
    public let isDefault: Bool
    public let video: Video?
    public let audio: Audio?
}
