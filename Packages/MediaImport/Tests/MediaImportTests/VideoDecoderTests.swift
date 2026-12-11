import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import MediaImport

// Expected samples are ffmpeg's decode of the same fixture: the red square at luma (4, 4), chroma (2, 2), and one
// pattern sample at luma (40, 30). Conforming decoders are bit-exact, so they match exactly.
struct VideoDecoderTests {
    private struct Reference {
        let luma: Int, cb: Int, cr: Int, pattern: Int
    }

    private func decodeAll(_ fixture: Fixture, codec: VideoCodec, containerColour: VideoColour? = nil,
                           threading: DecoderThreading = .frugal) throws -> [DecodedVideoFrame] {
        let decoder = try VideoDecoder(codec: codec, codecPrivate: fixture.codecPrivate, containerColour: containerColour,
                                       threading: threading)
        var frames: [DecodedVideoFrame] = []
        for packet in fixture.packets {
            frames += try decoder.decode(packet.data, presentationTime: packet.time)
        }
        return frames + (try decoder.drain())
    }

    private func expect(_ frame: DecodedVideoFrame, matches reference: Reference) {
        let pixels = Pixels(buffer: frame.pixelBuffer)
        #expect(pixels.luma(x: 4, y: 4) == reference.luma)
        #expect(pixels.cb(x: 2, y: 2) == reference.cb)
        #expect(pixels.cr(x: 2, y: 2) == reference.cr)
        #expect(pixels.luma(x: 40, y: 30) == reference.pattern)
    }

    private func size(_ frame: DecodedVideoFrame) -> [Int] {
        [CVPixelBufferGetWidth(frame.pixelBuffer), CVPixelBufferGetHeight(frame.pixelBuffer)]
    }

    @Test func vp8AtOddSizeGivesEveryFrameAtItsTime() throws {
        let fixture = try Fixture("vp8.ivf")
        let frames = try decodeAll(fixture, codec: try VideoCodec(codecID: "V_VP8"))

        #expect(frames.map(\.presentationTime) == fixture.packets.map(\.time))
        #expect(frames.allSatisfy { size($0) == [97, 63] })
        let first = try #require(frames.first)
        #expect(CVPixelBufferGetPixelFormatType(first.pixelBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(CVPixelBufferGetIOSurface(first.pixelBuffer) != nil)
        #expect(Pixels(buffer: first.pixelBuffer).attachment(kCVImageBufferYCbCrMatrixKey)
            == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        expect(first, matches: Reference(luma: 81, cb: 90, cr: 240, pattern: 185))
    }

    // The fixture is two streams back to back, 96x64 then 81x59; the first holds a superframe whose hidden alt-ref
    // frame is shown later by a 16-byte show-existing frame.
    @Test(arguments: [DecoderThreading.frugal, .allCores])
    func vp9ShowsEachFrameOnceAcrossSuperframesAndASizeChange(_ threading: DecoderThreading) throws {
        let fixture = try Fixture("vp9.ivf")
        let frames = try decodeAll(fixture, codec: .vp9, threading: threading)

        #expect(frames.map(\.presentationTime) == fixture.packets.map(\.time))
        #expect(frames.prefix(20).allSatisfy { size($0) == [96, 64] })
        #expect(frames.dropFirst(20).allSatisfy { size($0) == [81, 59] })
        expect(try #require(frames.first), matches: Reference(luma: 81, cb: 90, cr: 240, pattern: 174))
    }

    @Test func vp9Profile2KeepsTenBitsAndTakesTheTransferFromTheContainer() throws {
        let frames = try decodeAll(try Fixture("vp9-10bit.ivf"), codec: .vp9,
                                   containerColour: VideoColour(primaries: 9, transfer: 16, matrix: 1))
        let first = try #require(frames.first)
        let pixels = Pixels(buffer: first.pixelBuffer)

        #expect(frames.count == 6)
        #expect(CVPixelBufferGetPixelFormatType(first.pixelBuffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        // The bitstream's BT.2020 matrix wins over the container's; it signals no transfer or primaries.
        #expect(first.colour == VideoColour(primaries: 9, transfer: 16, matrix: 9, fullRange: false))
        #expect(pixels.attachment(kCVImageBufferTransferFunctionKey)
            == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        #expect(pixels.attachment(kCVImageBufferYCbCrMatrixKey) == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
        expect(first, matches: Reference(luma: 292, cb: 389, cr: 954, pattern: 78))
    }

    // Frame threading hands pictures out frames later than their data went in.
    @Test(arguments: [DecoderThreading.frugal, .allCores])
    func av1WithASequenceHeaderInCodecPrivateGivesEveryFrame(_ threading: DecoderThreading) throws {
        let fixture = try Fixture("av1.ivf", codecPrivate: "av1.av1c")
        let frames = try decodeAll(fixture, codec: try VideoCodec(codecID: "V_AV1"), threading: threading)

        #expect(frames.map(\.presentationTime) == fixture.packets.map(\.time))
        #expect(frames.allSatisfy { size($0) == [98, 66] })
        let first = try #require(frames.first)
        #expect(CVPixelBufferGetPixelFormatType(first.pixelBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        expect(first, matches: Reference(luma: 81, cb: 90, cr: 240, pattern: 64))
    }

    @Test func av1TenBitFullRangeKeepsItsSignalledColour() throws {
        let frames = try decodeAll(try Fixture("av1-10bit.ivf", codecPrivate: "av1-10bit.av1c"), codec: .av1)
        let first = try #require(frames.first)
        let pixels = Pixels(buffer: first.pixelBuffer)

        #expect(frames.count == 6)
        #expect(CVPixelBufferGetPixelFormatType(first.pixelBuffer) == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
        #expect(first.colour == VideoColour(primaries: 9, transfer: 16, matrix: 9, fullRange: true))
        #expect(pixels.attachment(kCVImageBufferColorPrimariesKey) == kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        #expect(pixels.attachment(kCVImageBufferTransferFunctionKey)
            == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        expect(first, matches: Reference(luma: 268, cb: 370, cr: 1015, pattern: 54))
    }

    @Test func rejectsUnknownCodecsAndCorruptFrames() throws {
        #expect(throws: MediaImportError.unsupportedCodec("V_MPEG4/ISO/AVC")) { try VideoCodec(codecID: "V_MPEG4/ISO/AVC") }
        let decoder = try VideoDecoder(codec: .vp9, codecPrivate: nil)
        #expect(throws: MediaImportError.undecodable) {
            try decoder.decode(Data(repeating: 0xFF, count: 64), presentationTime: .zero)
        }
    }
}
