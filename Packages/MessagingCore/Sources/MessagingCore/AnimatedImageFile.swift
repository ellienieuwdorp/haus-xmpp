import Foundation

/// An animated GIF, PNG or WebP as its sender made it, without its metadata: no comment, text, XMP, EXIF or other chunk
/// a decoder does not need for the picture. Pixels are never decoded or encoded again.
public struct AnimatedImageFile: Sendable {
    public enum Format: String, Sendable {
        case gif, png, webp
        public var mediaType: String { "image/" + rawValue }
    }

    public let format: Format
    public let width: Int
    public let height: Int
    /// The file's bytes in order, mostly slices of the original, so a mapped file is not copied onto the heap.
    public let pieces: [Data]
    public var size: Int { pieces.reduce(0) { $0 + $1.count } }

    /// Nil unless the file holds at least two whole frames.
    public init?(_ data: Data) {
        let found: (Format, Pieces)? = data.withUnsafeBytes { bytes in
            let reader = ImageBytes(bytes)
            if let gif = reader.gif() { return (.gif, gif) }
            if let png = reader.png() { return (.png, png) }
            return reader.webp().map { (.webp, $0) }
        }
        guard let (format, kept) = found, kept.frames > 1, kept.width > 0, kept.height > 0 else { return nil }
        self.format = format
        width = kept.width
        height = kept.height
        pieces = kept.pieces.map { piece in
            switch piece {
            case .range(let range): data[data.startIndex + range.lowerBound ..< data.startIndex + range.upperBound]
            case .bytes(let bytes): Data(bytes)
            }
        }
    }

    public func write(to url: URL) throws {
        try Data().write(to: url, options: .completeFileProtectionUntilFirstUserAuthentication)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        for piece in pieces { try file.write(contentsOf: piece) }
    }
}

private struct Pieces {
    enum Piece { case range(Range<Int>), bytes([UInt8]) }
    var width = 0
    var height = 0
    var frames = 0
    private(set) var pieces: [Piece] = []

    // Neighbours merge, so a file without metadata stays one slice.
    mutating func keep(_ range: Range<Int>) {
        if case .range(let last)? = pieces.last, last.upperBound == range.lowerBound {
            pieces[pieces.count - 1] = .range(last.lowerBound ..< range.upperBound)
        } else {
            pieces.append(.range(range))
        }
    }

    mutating func add(_ bytes: [UInt8], first: Bool = false) { pieces.insert(.bytes(bytes), at: first ? 0 : pieces.count) }

    var size: Int {
        pieces.reduce(0) { size, piece in
            switch piece {
            case .range(let range): size + range.count
            case .bytes(let bytes): size + bytes.count
            }
        }
    }
}

private struct ImageBytes {
    private let bytes: UnsafeRawBufferPointer
    init(_ bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

    private func tag(at offset: Int, length: Int = 4) -> String {
        offset + length <= bytes.count ? String(decoding: bytes[offset ..< offset + length], as: UTF8.self) : ""
    }

    private func little(_ offset: Int, _ length: Int) -> Int {
        (0 ..< length).reduce(0) { $0 | Int(bytes[offset + $1]) << (8 * $1) }
    }

    private func big32(_ offset: Int) -> Int { (0 ..< 4).reduce(0) { $0 << 8 | Int(bytes[offset + $1]) } }

    private static func little32(_ value: Int) -> [UInt8] { (0 ..< 4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }

    func gif() -> Pieces? {
        guard ["GIF87a", "GIF89a"].contains(tag(at: 0, length: 6)), bytes.count > 13 else { return nil }
        var kept = Pieces(width: little(6, 2), height: little(8, 2))
        var position = 13 + gifColors(bytes[10])
        guard position <= bytes.count else { return nil }
        kept.keep(0 ..< position)
        // Belongs to the next picture, and goes with a text block it belongs to.
        var control: Range<Int>?
        // A damaged end costs the frames after it, not the animation.
        scan: while position + 10 < bytes.count {
            let start = position
            switch bytes[start] {
            case 0x21:
                guard let end = gifBlocksEnd(start + 2) else { break scan }
                switch bytes[start + 1] {
                case 0xF9: control = start ..< end
                case 0x01: control = nil
                case 0xFF where ["NETSCAPE2.0", "ANIMEXTS1.0"].contains(tag(at: start + 3, length: 11)) && end - start == 19: kept.keep(start ..< end)
                default: break
                }
                position = end
            case 0x2C:
                guard let end = gifBlocksEnd(start + 11 + gifColors(bytes[start + 9])) else { break scan }
                if let control { kept.keep(control) }
                control = nil
                kept.keep(start ..< end)
                kept.frames += 1
                position = end
            default: break scan
            }
        }
        kept.add([0x3B])
        return kept
    }

    private func gifColors(_ flags: UInt8) -> Int { flags & 0x80 == 0 ? 0 : 3 << (Int(flags & 7) + 1) }

    private func gifBlocksEnd(_ start: Int) -> Int? {
        var position = start
        while position < bytes.count {
            let length = Int(bytes[position])
            position += 1 + length
            if length == 0 { return position }
        }
        return nil
    }

    private static let pngChunks: Set<String> = ["IHDR", "PLTE", "tRNS", "cHRM", "gAMA", "iCCP", "sRGB", "sBIT", "cICP", "acTL", "fcTL", "fdAT", "IDAT", "IEND"]

    func png() -> Pieces? {
        guard bytes.count > 33, bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) else { return nil }
        var kept = Pieces(width: big32(16), height: big32(20))
        kept.keep(0 ..< 8)
        var position = 8, animated = false
        while position + 12 <= bytes.count {
            let end = position + 12 + big32(position)
            guard end <= bytes.count else { return nil }
            let chunk = tag(at: position + 4)
            switch chunk {
            case "acTL": animated = true
            // A still says nothing before its picture.
            case "IDAT" where !animated: return nil
            case "fcTL": kept.frames += 1
            default: break
            }
            if Self.pngChunks.contains(chunk) { kept.keep(position ..< end) }
            if chunk == "IEND" { return kept }
            position = end
        }
        // Some encoders leave the end out, and decoders do without it.
        kept.add([0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82])
        return kept
    }

    func webp() -> Pieces? {
        guard tag(at: 0) == "RIFF", tag(at: 8) == "WEBP", tag(at: 12) == "VP8X",
              bytes.count > 30, little(16, 4) == 10, bytes[20] & 0x02 != 0 else { return nil }
        var kept = Pieces(width: 1 + little(24, 3), height: 1 + little(27, 3))
        for chunk in riffChunks(in: 12 ..< bytes.count) {
            switch tag(at: chunk.lowerBound) {
            case "VP8X" where chunk.lowerBound == 12:
                // Without the flags that announce EXIF and XMP.
                kept.add(Array(bytes[chunk.prefix(8)]) + [bytes[chunk.lowerBound + 8] & ~0x0C])
                kept.keep(chunk.dropFirst(9))
            case "ICCP", "ANIM": kept.keep(chunk)
            case "ANMF":
                let picture = riffChunks(in: chunk.dropFirst(24)).filter { ["ALPH", "VP8 ", "VP8L"].contains(tag(at: $0.lowerBound)) }
                guard let last = picture.last, tag(at: last.lowerBound) != "ALPH" else { break }
                kept.add(Array("ANMF".utf8) + Self.little32(16 + picture.reduce(0) { $0 + $1.count }))
                kept.keep(chunk.dropFirst(8).prefix(16))
                picture.forEach { kept.keep($0) }
                kept.frames += 1
            default: break
            }
        }
        kept.add(Array("RIFF".utf8) + Self.little32(4 + kept.size) + Array("WEBP".utf8), first: true)
        return kept
    }

    // Each whole chunk with its header and padding, up to a damaged one or stray bytes at the end.
    private func riffChunks(in range: Range<Int>) -> [Range<Int>] {
        var chunks: [Range<Int>] = [], position = range.lowerBound
        while position + 8 <= range.upperBound {
            let size = little(position + 4, 4), end = position + 8 + size + size % 2
            guard end <= range.upperBound else { break }
            chunks.append(position ..< end)
            position = end
        }
        return chunks
    }
}
