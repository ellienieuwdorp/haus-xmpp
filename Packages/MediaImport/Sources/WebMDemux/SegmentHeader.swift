import Foundation

// What precedes the first Cluster: the EBML header, Segment Info and Tracks.
struct SegmentHeader {
    static let maxTracks = 128
    static let maxCodecPrivateLength = 1 << 20

    var reader: EBMLReader
    var timestampScale: Int64 = 1_000_000
    var duration: Double?
    var tracks: [WebMTrack] = []
    // Tracks whose frames are compressed or encrypted; only `other` tracks get this far.
    var encodedTracks: Set<UInt64> = []
    // The end of the Segment's data, at most the end of the file.
    var segmentEnd = 0
    var firstCluster = 0

    init(data: Data) throws {
        reader = EBMLReader(data: data)
        let segment = try readEBMLHeader()
        segmentEnd = segment.size.map { min(segment.dataStart + $0, reader.count) } ?? reader.count
        try readUntilFirstCluster(from: segment.dataStart)
    }

    // Returns the Segment's header.
    private mutating func readEBMLHeader() throws -> ElementHeader {
        let header: ElementHeader
        do {
            guard let found = try reader.header(at: 0, limit: reader.count), found.id == ElementID.ebml else {
                throw WebMError.notWebM
            }
            header = found
            var docType = ""
            var idLength = reader.maxIDLength, sizeLength = reader.maxSizeLength
            try reader.forEachChild(of: header) { child in
                switch child.id {
                case ElementID.docType: docType = try reader.string(child)
                case ElementID.ebmlReadVersion: guard try reader.unsigned(child) == 1 else { throw WebMError.notWebM }
                case ElementID.ebmlMaxIDLength: idLength = try lengthLimit(child, cap: 4)
                case ElementID.ebmlMaxSizeLength: sizeLength = try lengthLimit(child, cap: 8)
                default: break
                }
            }
            guard docType == "webm" || docType == "matroska" else { throw WebMError.notWebM }
            reader.maxIDLength = idLength
            reader.maxSizeLength = sizeLength
        } catch {
            throw WebMError.notWebM
        }
        var position = try header.end()
        while let next = try reader.header(at: position, limit: reader.count) {
            if next.id == ElementID.segment { return next }
            position = try next.end()
        }
        throw WebMError.notWebM
    }

    // A declared maximum above what this reader stores is capped: IDs over 4 bytes are not Matroska IDs.
    private func lengthLimit(_ element: ElementHeader, cap: Int) throws -> Int {
        let value = try reader.unsigned(element)
        guard value >= 1, value <= 8 else { throw WebMError.notWebM }
        return min(Int(value), cap)
    }

    private mutating func readUntilFirstCluster(from start: Int) throws {
        var position = start
        var sawTracks = false
        firstCluster = segmentEnd
        while position < segmentEnd, let element = try reader.header(at: position, limit: segmentEnd) {
            switch element.id {
            case ElementID.cluster:
                guard sawTracks else { throw WebMError.unsupported("Tracks after the first Cluster") }
                firstCluster = position
                return
            case ElementID.ebml, ElementID.segment:
                position = segmentEnd
                continue
            case ElementID.info:
                try readInfo(element)
            case ElementID.tracks where !sawTracks:
                try readTracks(element)
                sawTracks = true
            default:
                break
            }
            position = try element.end()
        }
        guard sawTracks else { throw WebMError.truncated }
    }

    private mutating func readInfo(_ info: ElementHeader) throws {
        var scale = UInt64(timestampScale)
        var found: Double?
        try reader.forEachChild(of: info) { child in
            switch child.id {
            case ElementID.timestampScale: scale = try reader.unsigned(child)
            case ElementID.duration: found = try reader.float(child)
            default: break
            }
        }
        guard scale > 0, scale <= UInt64(Int64.max) else { throw WebMError.malformed }
        timestampScale = Int64(scale)
        duration = found
    }

    private mutating func readTracks(_ element: ElementHeader) throws {
        var found: [WebMTrack] = []
        var encoded: Set<UInt64> = []
        var numbers: Set<UInt64> = []
        try reader.forEachChild(of: element) { child in
            guard child.id == ElementID.trackEntry else { return }
            guard found.count < Self.maxTracks else { throw WebMError.unsupported("more than \(Self.maxTracks) tracks") }
            let (track, isEncoded) = try readTrackEntry(child)
            guard numbers.insert(track.number).inserted else { throw WebMError.malformed }
            if isEncoded {
                guard track.kind == .other else { throw WebMError.unsupported("ContentEncoding on track \(track.number)") }
                encoded.insert(track.number)
            }
            found.append(track)
        }
        tracks = found
        encodedTracks = encoded
    }

    private func readTrackEntry(_ entry: ElementHeader) throws -> (WebMTrack, Bool) {
        var draft = TrackDraft()
        try reader.forEachChild(of: entry) { child in
            switch child.id {
            case ElementID.trackNumber: draft.number = try reader.unsigned(child)
            case ElementID.trackType: draft.type = try reader.unsigned(child)
            case ElementID.flagEnabled: draft.isEnabled = try reader.unsigned(child) != 0
            case ElementID.flagDefault: draft.isDefault = try reader.unsigned(child) != 0
            case ElementID.defaultDuration: draft.defaultDuration = try reader.unsigned(child)
            case ElementID.codecID: draft.codecID = try reader.string(child)
            case ElementID.codecPrivate: draft.codecPrivate = try reader.copy(child, maxLength: Self.maxCodecPrivateLength)
            case ElementID.codecDelay: draft.codecDelay = try reader.unsigned(child)
            case ElementID.seekPreRoll: draft.seekPreRoll = try reader.unsigned(child)
            case ElementID.contentEncodings: draft.isEncoded = true
            case ElementID.video: draft.video = try readVideo(child)
            case ElementID.audio: draft.audio = try readAudio(child)
            default: break
            }
        }
        return try (draft.track(), draft.isEncoded)
    }

    private func readVideo(_ element: ElementHeader) throws -> WebMTrack.Video {
        var width: UInt64 = 0, height: UInt64 = 0, unit: UInt64 = 0, alpha: UInt64 = 0
        var displayWidth: UInt64?, displayHeight: UInt64?
        var colour: WebMTrack.Colour?
        try reader.forEachChild(of: element) { child in
            switch child.id {
            case ElementID.pixelWidth: width = try reader.unsigned(child)
            case ElementID.pixelHeight: height = try reader.unsigned(child)
            case ElementID.displayWidth: displayWidth = try reader.unsigned(child)
            case ElementID.displayHeight: displayHeight = try reader.unsigned(child)
            case ElementID.displayUnit: unit = try reader.unsigned(child)
            case ElementID.alphaMode: alpha = try reader.unsigned(child)
            case ElementID.colour: colour = try readColour(child)
            default: break
            }
        }
        return WebMTrack.Video(
            pixelWidth: width, pixelHeight: height, displayWidth: displayWidth, displayHeight: displayHeight,
            displayUnit: unit, alphaMode: alpha, colour: colour
        )
    }

    private func readColour(_ element: ElementHeader) throws -> WebMTrack.Colour {
        var values: [UInt32: UInt64] = [:]
        let wanted: Set = [
            ElementID.matrixCoefficients, ElementID.bitsPerChannel, ElementID.range,
            ElementID.transferCharacteristics, ElementID.primaries,
        ]
        try reader.forEachChild(of: element) { child in
            if wanted.contains(child.id) { values[child.id] = try reader.unsigned(child) }
        }
        return WebMTrack.Colour(
            matrixCoefficients: values[ElementID.matrixCoefficients], bitsPerChannel: values[ElementID.bitsPerChannel],
            range: values[ElementID.range], transferCharacteristics: values[ElementID.transferCharacteristics],
            primaries: values[ElementID.primaries]
        )
    }

    private func readAudio(_ element: ElementHeader) throws -> WebMTrack.Audio {
        var frequency = 8000.0, channels: UInt64 = 1
        var outputFrequency: Double?, bitDepth: UInt64?
        try reader.forEachChild(of: element) { child in
            switch child.id {
            case ElementID.samplingFrequency: frequency = try reader.float(child)
            case ElementID.outputSamplingFrequency: outputFrequency = try reader.float(child)
            case ElementID.channels: channels = try reader.unsigned(child)
            case ElementID.bitDepth: bitDepth = try reader.unsigned(child)
            default: break
            }
        }
        return WebMTrack.Audio(samplingFrequency: frequency, outputSamplingFrequency: outputFrequency, channels: channels, bitDepth: bitDepth)
    }
}

private struct TrackDraft {
    var number: UInt64 = 0
    var type: UInt64 = 0
    var isEnabled = true
    var isDefault = true
    var defaultDuration: UInt64?
    var codecID = ""
    var codecPrivate: Data?
    var codecDelay: UInt64 = 0
    var seekPreRoll: UInt64 = 0
    var isEncoded = false
    var video: WebMTrack.Video?
    var audio: WebMTrack.Audio?

    // Frame times are Int64 nanoseconds, so a DefaultDuration beyond that range cannot be applied.
    func track() throws -> WebMTrack {
        guard number > 0, (defaultDuration ?? 0) <= UInt64(Int64.max) else { throw WebMError.malformed }
        let kind: WebMTrack.Kind = switch type {
        case 1: .video
        case 2: .audio
        default: .other
        }
        return WebMTrack(
            number: number, kind: kind, codecID: codecID, codecPrivate: codecPrivate, codecDelay: codecDelay,
            seekPreRoll: seekPreRoll, defaultDuration: defaultDuration == 0 ? nil : defaultDuration,
            isEnabled: isEnabled, isDefault: isDefault, video: video, audio: audio
        )
    }
}
