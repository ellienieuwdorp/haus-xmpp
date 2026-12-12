import Foundation

// Element IDs keep their length-marker bits, as they appear in the file.
enum ElementID {
    static let ebml: UInt32 = 0x1A45_DFA3
    static let ebmlReadVersion: UInt32 = 0x42F7
    static let ebmlMaxIDLength: UInt32 = 0x42F2
    static let ebmlMaxSizeLength: UInt32 = 0x42F3
    static let docType: UInt32 = 0x4282

    static let segment: UInt32 = 0x1853_8067
    static let seekHead: UInt32 = 0x114D_9B74
    static let info: UInt32 = 0x1549_A966
    static let tracks: UInt32 = 0x1654_AE6B
    static let cluster: UInt32 = 0x1F43_B675
    static let cues: UInt32 = 0x1C53_BB6B
    static let chapters: UInt32 = 0x1043_A770
    static let tags: UInt32 = 0x1254_C367
    static let attachments: UInt32 = 0x1941_A469

    static let timestampScale: UInt32 = 0x2A_D7B1
    static let duration: UInt32 = 0x4489

    static let trackEntry: UInt32 = 0xAE
    static let trackNumber: UInt32 = 0xD7
    static let trackType: UInt32 = 0x83
    static let flagEnabled: UInt32 = 0xB9
    static let flagDefault: UInt32 = 0x88
    static let defaultDuration: UInt32 = 0x23_E383
    static let codecID: UInt32 = 0x86
    static let codecPrivate: UInt32 = 0x63A2
    static let codecDelay: UInt32 = 0x56AA
    static let seekPreRoll: UInt32 = 0x56BB
    static let contentEncodings: UInt32 = 0x6D80
    static let video: UInt32 = 0xE0
    static let audio: UInt32 = 0xE1

    static let pixelWidth: UInt32 = 0xB0
    static let pixelHeight: UInt32 = 0xBA
    static let displayWidth: UInt32 = 0x54B0
    static let displayHeight: UInt32 = 0x54BA
    static let displayUnit: UInt32 = 0x54B2
    static let alphaMode: UInt32 = 0x53C0
    static let colour: UInt32 = 0x55B0
    static let matrixCoefficients: UInt32 = 0x55B1
    static let bitsPerChannel: UInt32 = 0x55B2
    static let range: UInt32 = 0x55B9
    static let transferCharacteristics: UInt32 = 0x55BA
    static let primaries: UInt32 = 0x55BB

    static let samplingFrequency: UInt32 = 0xB5
    static let outputSamplingFrequency: UInt32 = 0x78B5
    static let channels: UInt32 = 0x9F
    static let bitDepth: UInt32 = 0x6264

    static let timestamp: UInt32 = 0xE7
    static let silentTracks: UInt32 = 0x5854
    static let position: UInt32 = 0xA7
    static let prevSize: UInt32 = 0xAB
    static let simpleBlock: UInt32 = 0xA3
    static let blockGroup: UInt32 = 0xA0
    static let encryptedBlock: UInt32 = 0xAF
    static let block: UInt32 = 0xA1
    static let blockDuration: UInt32 = 0x9B
    static let referenceBlock: UInt32 = 0xFB
    static let discardPadding: UInt32 = 0x75A2

    static let void: UInt32 = 0xEC
    static let crc32: UInt32 = 0xBF
}

struct ElementHeader {
    let id: UInt32
    let dataStart: Int
    // nil when the element declares an unknown size, which only Segment and Cluster may.
    let size: Int?

    func end() throws -> Int {
        guard let size else { throw WebMError.malformed }
        return dataStart + size
    }
}

struct VariableInteger {
    let value: UInt64
    let length: Int
    let isAllOnes: Bool
}

// Reads EBML from a byte buffer. Every offset is checked before it is read, so no input traps.
struct EBMLReader {
    static let maxStringLength = 1024

    let data: Data
    var maxIDLength = 4
    var maxSizeLength = 8

    var count: Int { data.count }

    func byte(at offset: Int) -> UInt8 {
        data[data.startIndex + offset]
    }

    // nil when the integer runs past `limit`.
    func variableInteger(at offset: Int, limit: Int, maxLength: Int) throws -> VariableInteger? {
        guard offset < limit else { return nil }
        let first = byte(at: offset)
        let length = first.leadingZeroBitCount + 1
        guard first != 0, length <= maxLength else { throw WebMError.malformed }
        guard length <= limit - offset else { return nil }
        let mask = UInt64(0xFF) >> length
        var value = UInt64(first) & mask
        var isAllOnes = value == mask
        for index in 1..<length {
            let next = byte(at: offset + index)
            value = value << 8 | UInt64(next)
            isAllOnes = isAllOnes && next == 0xFF
        }
        return VariableInteger(value: value, length: length, isAllOnes: isAllOnes)
    }

    // nil when the header runs past `limit`.
    func header(at offset: Int, limit: Int) throws -> ElementHeader? {
        guard let id = try variableInteger(at: offset, limit: limit, maxLength: maxIDLength) else { return nil }
        guard !id.isAllOnes else { throw WebMError.malformed }
        let sizeOffset = offset + id.length
        guard let size = try variableInteger(at: sizeOffset, limit: limit, maxLength: maxSizeLength) else { return nil }
        var rawID: UInt32 = 0
        for index in 0..<id.length {
            rawID = rawID << 8 | UInt32(byte(at: offset + index))
        }
        return ElementHeader(id: rawID, dataStart: sizeOffset + size.length, size: size.isAllOnes ? nil : Int(size.value))
    }

    // Calls `body` for each child of a known-size element that lies wholly inside the buffer.
    func forEachChild(of parent: ElementHeader, _ body: (ElementHeader) throws -> Void) throws {
        let end = try parent.end()
        guard end <= count else { throw WebMError.truncated }
        var position = parent.dataStart
        while position < end {
            guard let child = try header(at: position, limit: end) else { throw WebMError.malformed }
            let childEnd = try child.end()
            guard childEnd <= end else { throw WebMError.malformed }
            try body(child)
            position = childEnd
        }
    }

    func unsigned(_ element: ElementHeader) throws -> UInt64 {
        let end = try checkedEnd(element)
        guard end - element.dataStart <= 8 else { throw WebMError.malformed }
        var value: UInt64 = 0
        for offset in element.dataStart..<end {
            value = value << 8 | UInt64(byte(at: offset))
        }
        return value
    }

    func signed(_ element: ElementHeader) throws -> Int64 {
        let length = try checkedEnd(element) - element.dataStart
        let raw = try unsigned(element)
        guard length > 0, length < 8 else { return Int64(bitPattern: raw) }
        let shift = UInt64(64 - length * 8)
        return Int64(bitPattern: raw << shift) >> shift
    }

    func float(_ element: ElementHeader) throws -> Double {
        let length = try checkedEnd(element) - element.dataStart
        let raw = try unsigned(element)
        let value: Double
        switch length {
        case 0: value = 0
        case 4: value = Double(Float(bitPattern: UInt32(truncatingIfNeeded: raw)))
        case 8: value = Double(bitPattern: raw)
        default: throw WebMError.malformed
        }
        guard value.isFinite else { throw WebMError.malformed }
        return value
    }

    func string(_ element: ElementHeader) throws -> String {
        let bytes = try copy(element, maxLength: Self.maxStringLength)
        let trimmed = bytes.prefix { $0 != 0 }
        return String(decoding: trimmed, as: UTF8.self)
    }

    func copy(_ element: ElementHeader, maxLength: Int) throws -> Data {
        let end = try checkedEnd(element)
        guard end - element.dataStart <= maxLength else { throw WebMError.malformed }
        return copy(element.dataStart..<end)
    }

    // A fresh, zero-based copy, so a frame never shares the mapped file or its indices.
    func copy(_ range: Range<Int>) -> Data {
        let base = data.startIndex
        return data[(base + range.lowerBound)..<(base + range.upperBound)].withUnsafeBytes { Data($0) }
    }

    private func checkedEnd(_ element: ElementHeader) throws -> Int {
        let end = try element.end()
        guard end <= count else { throw WebMError.truncated }
        return end
    }
}
