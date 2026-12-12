import CoreMedia
import Foundation

struct DecodedAudio {
    let samples: [Float]
    let sampleRate: Int
    let channelCount: Int
    let presentationTime: CMTime

    var frameCount: Int { samples.count / channelCount }
}

protocol AudioBackend: AnyObject {
    var sampleRate: Int { get }
    var channelCount: Int { get }
    func decode(_ packet: Data) throws(MediaImportError) -> (samples: [Float], droppedFrames: Int)
}

final class AudioDecoder {
    private let backend: any AudioBackend

    var sampleRate: Int { backend.sampleRate }
    var channelCount: Int { backend.channelCount }

    // Opus takes its OpusHead and decodes at 48 kHz; Vorbis takes its three headers in Xiph lacing. The container's
    // `sampleRate` and `channelCount` matter only to Opus without an OpusHead.
    init(codec: AudioCodec, codecPrivate: Data?, sampleRate: Int, channelCount: Int) throws(MediaImportError) {
        switch codec {
        case .opus: backend = try OpusBackend(head: codecPrivate, channelCount: channelCount)
        case .vorbis: backend = try VorbisBackend(headers: codecPrivate)
        }
    }

    // Nil when the packet yields no samples, as Vorbis's first does. The time moves past samples cut from the start.
    func decode(_ packet: Data, presentationTime: CMTime) throws(MediaImportError) -> DecodedAudio? {
        let (samples, dropped) = try backend.decode(packet)
        guard !samples.isEmpty else { return nil }
        let time = dropped == 0 ? presentationTime
            : presentationTime + CMTime(value: CMTimeValue(dropped), timescale: CMTimeScale(backend.sampleRate))
        return DecodedAudio(samples: samples, sampleRate: backend.sampleRate, channelCount: backend.channelCount,
                            presentationTime: time)
    }
}
