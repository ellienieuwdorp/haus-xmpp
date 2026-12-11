import Foundation

extension EBMLReader {
    // The byte ranges of the frames in a block's payload, checked against the payload's end.
    func frameRanges(_ block: Block) throws -> [Range<Int>] {
        let payload = block.payload
        guard block.lacing != .unlaced else { return [payload] }
        guard !payload.isEmpty else { throw WebMError.malformed }
        let count = Int(byte(at: payload.lowerBound)) + 1
        var position = payload.lowerBound + 1
        let sizes: [Int]
        switch block.lacing {
        case .unlaced:
            sizes = []
        case .xiph:
            sizes = try xiphSizes(count: count, position: &position, end: payload.upperBound)
        case .ebml:
            sizes = try ebmlSizes(count: count, position: &position, end: payload.upperBound)
        case .fixed:
            let remaining = payload.upperBound - position
            guard remaining % count == 0 else { throw WebMError.malformed }
            sizes = Array(repeating: remaining / count, count: count - 1)
        }
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(count)
        for size in sizes {
            guard size <= payload.upperBound - position else { throw WebMError.malformed }
            ranges.append(position..<(position + size))
            position += size
        }
        ranges.append(position..<payload.upperBound)
        return ranges
    }

    // The number of frames, read from the lace header alone.
    func frameCount(_ block: Block) -> Int {
        guard block.lacing != .unlaced, !block.payload.isEmpty else { return 1 }
        return Int(byte(at: block.payload.lowerBound)) + 1
    }

    // Each size is a run of bytes summed until one is below 255.
    private func xiphSizes(count: Int, position: inout Int, end: Int) throws -> [Int] {
        var sizes: [Int] = []
        var total = 0
        for _ in 1..<count {
            var size = 0
            var next: UInt8 = 255
            while next == 255 {
                guard position < end else { throw WebMError.malformed }
                next = byte(at: position)
                size += Int(next)
                position += 1
            }
            total += size
            guard total <= end - position else { throw WebMError.malformed }
            sizes.append(size)
        }
        return sizes
    }

    // The first size is an unsigned EBML integer; each later one is a signed difference from the size before it.
    private func ebmlSizes(count: Int, position: inout Int, end: Int) throws -> [Int] {
        guard count > 1 else { return [] }
        guard let first = try variableInteger(at: position, limit: end, maxLength: 8) else { throw WebMError.malformed }
        position += first.length
        guard first.value <= UInt64(end - position) else { throw WebMError.malformed }
        var sizes = [Int(first.value)]
        var total = sizes[0]
        for _ in 2..<count {
            guard let delta = try variableInteger(at: position, limit: end, maxLength: 8) else { throw WebMError.malformed }
            position += delta.length
            let bias = (Int64(1) << (7 * delta.length - 1)) - 1
            let size = Int64(sizes[sizes.count - 1]) + Int64(delta.value) - bias
            guard size >= 0, size <= Int64(end - position) - Int64(total) else { throw WebMError.malformed }
            sizes.append(Int(size))
            total += Int(size)
        }
        return sizes
    }
}
