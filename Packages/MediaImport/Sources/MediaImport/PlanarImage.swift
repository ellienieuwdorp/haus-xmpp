import Accelerate
import CoreVideo

// One decoded picture as a decoder library hands it out: Y, Cb and Cr planes, borrowed only for the duration of a
// callback. Samples deeper than 8 bits are little-endian UInt16 holding the value in the low bits.
struct PlanarImage {
    var width: Int
    var height: Int
    var bitDepth: Int
    // log2 of the chroma subsampling: (1, 1) for 4:2:0, (1, 0) for 4:2:2, (0, 0) for 4:4:4.
    var chromaShiftX: Int
    var chromaShiftY: Int
    var luma: UnsafeRawPointer
    var lumaStride: Int
    // Nil for monochrome pictures.
    var cb: UnsafeRawPointer?
    var cr: UnsafeRawPointer?
    var chromaStride: Int
    var colour: VideoColour
}

// Copies planar pictures into IOSurface-backed 4:2:0 biplanar pixel buffers from a pool that follows the picture's
// size and format, so a stream that changes resolution gets buffers of the new size.
final class PixelBufferMaker {
    private var pool: CVPixelBufferPool?
    private var poolKey: (width: Int, height: Int, format: OSType)?

    func make(from image: PlanarImage, colour: VideoColour) throws(MediaImportError) -> CVPixelBuffer {
        let deep = image.bitDepth > 8
        let full = colour.fullRange ?? false
        let format = switch (deep, full) {
        case (false, false): kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case (false, true): kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case (true, false): kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case (true, true): kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        }
        let buffer = try makeBuffer(width: image.width, height: image.height, format: format)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let luma = Plane(buffer, 0), let chroma = Plane(buffer, 1) else { throw .undecodable }
        if deep {
            Self.copyDeepLuma(image, to: luma)
            if !Self.interleaveDeep420(image, to: chroma) { Self.interleave(image, to: chroma, sample: UInt16.self) }
        } else {
            for row in 0..<image.height {
                luma.row(row).copyMemory(from: image.luma + row * image.lumaStride, byteCount: image.width)
            }
            if !Self.interleave420(image, to: chroma) { Self.interleave(image, to: chroma, sample: UInt8.self) }
        }
        colour.attach(to: buffer)
        return buffer
    }

    private func makeBuffer(width: Int, height: Int, format: OSType) throws(MediaImportError) -> CVPixelBuffer {
        if poolKey.map({ $0 != (width, height, format) }) ?? true {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            ]
            var created: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created)
            pool = created
            poolKey = (width, height, format)
        }
        var buffer: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
            throw .undecodable
        }
        return buffer
    }

    // The 4:2:0 cases avoid generic code and range iteration, which unoptimised builds call per sample, slowing 1080p
    // to a few frames a second. 8 bits go through vImage.
    private static func interleave420(_ image: PlanarImage, to out: Plane) -> Bool {
        guard image.chromaShiftX == 1, image.chromaShiftY == 1, let cb = image.cb, let cr = image.cr else { return false }
        let width = vImagePixelCount(min(out.width, (image.width + 1) / 2))
        let height = vImagePixelCount(min(out.height, (image.height + 1) / 2))
        var cbPlane = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: cb), height: height, width: width,
                                    rowBytes: image.chromaStride)
        var crPlane = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: cr), height: height, width: width,
                                    rowBytes: image.chromaStride)
        return withUnsafePointer(to: &cbPlane) { cbPlane in
            withUnsafePointer(to: &crPlane) { crPlane in
                var sources: [UnsafePointer<vImage_Buffer>?] = [cbPlane, crPlane]
                var targets: [UnsafeMutableRawPointer?] = [out.base, out.base + 1]
                return vImageConvert_PlanarToChunky8(&sources, &targets, 2, 2, width, height, out.stride,
                                                     vImage_Flags(kvImageNoFlags)) == kvImageNoError
            }
        }
    }

    private static func interleaveDeep420(_ image: PlanarImage, to out: Plane) -> Bool {
        guard image.chromaShiftX == 1, image.chromaShiftY == 1, let cb = image.cb, let cr = image.cr else { return false }
        let shift = UInt16(16 - image.bitDepth)
        let width = min(out.width, (image.width + 1) / 2), height = min(out.height, (image.height + 1) / 2)
        var row = 0
        while row < height {
            let cbRow = (cb + row * image.chromaStride).assumingMemoryBound(to: UInt16.self)
            let crRow = (cr + row * image.chromaStride).assumingMemoryBound(to: UInt16.self)
            let target = out.row(row).assumingMemoryBound(to: UInt16.self)
            var column = 0
            while column < width {
                target[2 &* column] = cbRow[column] &<< shift
                target[2 &* column &+ 1] = crRow[column] &<< shift
                column &+= 1
            }
            row &+= 1
        }
        return true
    }

    // The 10-bit biplanar formats keep each sample in the high bits of a UInt16.
    private static func copyDeepLuma(_ image: PlanarImage, to out: Plane) {
        let shift = UInt16(16 - image.bitDepth)
        var row = 0
        while row < image.height {
            let source = (image.luma + row * image.lumaStride).assumingMemoryBound(to: UInt16.self)
            let target = out.row(row).assumingMemoryBound(to: UInt16.self)
            var column = 0
            while column < image.width {
                target[column] = source[column] &<< shift
                column &+= 1
            }
            row &+= 1
        }
    }

    // Writes Cb,Cr pairs at 4:2:0, averaging over the source samples each output sample covers when the source has
    // more chroma than that. Monochrome pictures get neutral chroma.
    private static func interleave<Sample: FixedWidthInteger & UnsignedInteger>(
        _ image: PlanarImage, to out: Plane, sample: Sample.Type
    ) {
        let width = out.width, height = out.height
        let shift = Sample.bitWidth - (Sample.bitWidth == 8 ? 8 : image.bitDepth)
        guard let cb = image.cb, let cr = image.cr else {
            let neutral = Sample(1 << (image.bitDepth - 1)) << shift
            for row in 0..<height {
                let target = out.row(row).assumingMemoryBound(to: Sample.self)
                for index in 0..<(width * 2) { target[index] = neutral }
            }
            return
        }
        let stepX = 1 << (1 - image.chromaShiftX), stepY = 1 << (1 - image.chromaShiftY)
        let sourceWidth = (image.width + (1 << image.chromaShiftX) - 1) >> image.chromaShiftX
        let sourceHeight = (image.height + (1 << image.chromaShiftY) - 1) >> image.chromaShiftY
        let planes = [cb, cr]
        for row in 0..<height {
            let target = out.row(row).assumingMemoryBound(to: Sample.self)
            let top = min(row * stepY, sourceHeight - 1), bottom = min(row * stepY + stepY - 1, sourceHeight - 1)
            if stepX == 1 && stepY == 1 {
                let cbRow = (cb + top * image.chromaStride).assumingMemoryBound(to: Sample.self)
                let crRow = (cr + top * image.chromaStride).assumingMemoryBound(to: Sample.self)
                for column in 0..<min(width, sourceWidth) {
                    target[2 * column] = cbRow[column] << shift
                    target[2 * column + 1] = crRow[column] << shift
                }
                continue
            }
            for column in 0..<width {
                let left = min(column * stepX, sourceWidth - 1), right = min(column * stepX + stepX - 1, sourceWidth - 1)
                for (offset, plane) in planes.enumerated() {
                    let upper = (plane + top * image.chromaStride).assumingMemoryBound(to: Sample.self)
                    let lower = (plane + bottom * image.chromaStride).assumingMemoryBound(to: Sample.self)
                    let sum = Int(upper[left]) + Int(upper[right]) + Int(lower[left]) + Int(lower[right])
                    target[2 * column + offset] = Sample((sum + 2) / 4) << shift
                }
            }
        }
    }
}

// One plane of a locked pixel buffer.
private struct Plane {
    let base: UnsafeMutableRawPointer
    let stride: Int
    let width: Int
    let height: Int

    init?(_ buffer: CVPixelBuffer, _ index: Int) {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, index) else { return nil }
        self.base = base
        stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, index)
        width = CVPixelBufferGetWidthOfPlane(buffer, index)
        height = CVPixelBufferGetHeightOfPlane(buffer, index)
    }

    func row(_ row: Int) -> UnsafeMutableRawPointer { base + row * stride }
}
