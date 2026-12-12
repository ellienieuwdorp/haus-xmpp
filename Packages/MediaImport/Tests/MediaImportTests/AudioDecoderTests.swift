import CoreMedia
import Foundation
import Testing
@testable import MediaImport

// The fixtures carry a 440 Hz sine on the left channel and a 1000 Hz sine on the right, half a second long.
struct AudioDecoderTests {
    private func decodeAll(_ fixture: Fixture, decoder: AudioDecoder) throws -> [DecodedAudio] {
        try fixture.packets.compactMap { try decoder.decode($0.data, presentationTime: $0.time) }
    }

    // Frequency from zero crossings over the middle of the signal, away from the encoder's onset.
    private func frequency(_ chunks: [DecodedAudio], channel: Int) -> Double {
        let channels = chunks[0].channelCount
        let samples = chunks.flatMap(\.samples).enumerated().filter { $0.offset % channels == channel }.map(\.element)
        let window = samples[(samples.count / 4)..<(samples.count * 3 / 4)]
        let crossings = zip(window, window.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        return Double(crossings) / 2 / (Double(window.count) / Double(chunks[0].sampleRate))
    }

    @Test func opusDropsThePreSkipAndDecodesAt48kHz() throws {
        let fixture = try Fixture("opus.ivf", codecPrivate: "opus.head")
        let decoder = try AudioDecoder(codec: try AudioCodec(codecID: "A_OPUS"), codecPrivate: fixture.codecPrivate,
                                       sampleRate: 48_000, channelCount: 2)
        let chunks = try decodeAll(fixture, decoder: decoder)
        let first = try #require(chunks.first)

        #expect(first.sampleRate == 48_000 && first.channelCount == 2)
        let frames: Int = chunks.map(\.frameCount).reduce(0, +)
        // 26 packets of 20 ms less the 312-frame pre-skip the head declares, however AudioToolbox splits it with us.
        #expect(frames == 26 * 960 - 312)
        // The first packet starts 7 ms (6.5 ms rounded) early; dropping its pre-skip brings it to zero.
        #expect(abs(first.presentationTime.seconds) < 0.001)
        #expect(abs(frequency(chunks, channel: 0) - 440) < 5)
        #expect(abs(frequency(chunks, channel: 1) - 1_000) < 10)
    }

    @Test func vorbisDecodesFromItsLacedHeaders() throws {
        let fixture = try Fixture("vorbis.ivf", codecPrivate: "vorbis.headers")
        let decoder = try AudioDecoder(codec: try AudioCodec(codecID: "A_VORBIS"), codecPrivate: fixture.codecPrivate,
                                       sampleRate: 44_100, channelCount: 2)
        let chunks = try decodeAll(fixture, decoder: decoder)
        let first = try #require(chunks.first)

        #expect(first.sampleRate == 44_100 && first.channelCount == 2)
        // The first packet only primes the overlap, so output starts with the second, at zero.
        #expect(chunks.count == fixture.packets.count - 1)
        #expect(first.presentationTime == .zero)
        #expect(abs(frequency(chunks, channel: 0) - 440) < 5)
        #expect(abs(frequency(chunks, channel: 1) - 1_000) < 10)
    }

    @Test func rejectsUnknownCodecsAndMissingHeaders() {
        #expect(throws: MediaImportError.unsupportedCodec("A_AAC")) { try AudioCodec(codecID: "A_AAC") }
        #expect(throws: MediaImportError.undecodable) {
            try AudioDecoder(codec: .vorbis, codecPrivate: nil, sampleRate: 44_100, channelCount: 2)
        }
    }
}
