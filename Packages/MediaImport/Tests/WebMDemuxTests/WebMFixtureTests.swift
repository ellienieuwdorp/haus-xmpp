import Foundation
import Testing
import WebMDemux

// Expected values come from ffprobe 9.1 on the committed fixtures (`ffprobe -show_packets`). ffprobe moves audio
// earlier by the track's CodecDelay rounded to milliseconds; the reader reports the stored times, so the tests add it
// back.
@Suite struct WebMFixtureTests {
    static let videoPTS: [Int64] = Array(stride(from: 0, through: 900, by: 100))
    static let videoKeyframePTS: [Int64] = [0, 500]
    static let opusPTS: [Int64] = [-7] + Array(stride(from: 14, through: 994, by: 20))
    static let vorbisPTS: [Int64] = [
        -21, 0, 21, 43, 64, 85, 107, 128, 149, 171, 192, 213, 235, 256, 277, 299, 320, 341, 363, 384, 405, 427, 448, 469,
        491, 512, 533, 555, 576, 597, 619, 640, 661, 683, 704, 725, 747, 768, 789, 811, 832, 853, 875, 896, 917, 939, 960, 981,
    ]

    @Test(arguments: [("vp8-opus.webm", "V_VP8"), ("vp9-opus.webm", "V_VP9"), ("av1-opus.webm", "V_AV1")])
    func ffmpegWebMMatchesFFprobe(name: String, videoCodec: String) throws {
        let reader = try WebMReader(url: fixture(name))
        let video = try #require(reader.tracks.first)
        let audio = try #require(reader.tracks.last)
        #expect(reader.tracks.count == 2)
        #expect(video.number == 1 && video.kind == .video && video.codecID == videoCodec)
        #expect(video.defaultDuration == 100_000_000)
        #expect(video.video?.pixelWidth == 96 && video.video?.pixelHeight == 64)
        #expect(audio.number == 2 && audio.kind == .audio && audio.codecID == "A_OPUS")
        #expect(audio.codecDelay == 6_500_000 && audio.seekPreRoll == 80_000_000)
        #expect(audio.audio?.samplingFrequency == 48_000 && audio.audio?.channels == 1 && audio.audio?.outputSamplingFrequency == nil)
        #expect(audio.codecPrivate?.prefix(8) == Data("OpusHead".utf8))
        #expect(reader.duration == 1_008_000_000)

        let firstFrames = [try reader.nextFrame(), try reader.nextFrame()].compactMap(\.self).map(FrameSummary.init)
        #expect(try reader.scanDuration() == 1_008_000_000)
        let frames = try firstFrames + readAll(reader)

        let videoFrames = frames.filter { $0.track == 1 }
        #expect(videoFrames.map { $0.timestamp / 1_000_000 } == Self.videoPTS)
        #expect(videoFrames.filter(\.isKeyframe).map { $0.timestamp / 1_000_000 } == Self.videoKeyframePTS)
        #expect(videoFrames.allSatisfy { $0.duration == 100_000_000 })

        let audioFrames = frames.filter { $0.track == 2 }
        #expect(audioFrames.map { $0.timestamp / 1_000_000 - 7 } == Self.opusPTS)
        #expect(audioFrames.allSatisfy { $0.isKeyframe })
        #expect(audioFrames.dropLast().allSatisfy { $0.duration == 20_000_000 && $0.discardPadding == nil })
        #expect(audioFrames.last?.duration == 7_000_000 && audioFrames.last?.discardPadding == 13_500_000)
    }

    @Test func matroskaWithVorbisNegativeBlockTimesAndBlockGroups() throws {
        let reader = try WebMReader(url: fixture("vp9-vorbis.mkv"))
        let audio = try #require(reader.tracks.last)
        #expect(audio.codecID == "A_VORBIS" && audio.audio?.channels == 2 && audio.audio?.samplingFrequency == 48_000)
        #expect(audio.codecPrivate?.first == 2)
        #expect(audio.codecDelay == 21_333_333)
        #expect(reader.duration == 1_021_000_000)

        let frames = try readAll(reader)
        // The second Cluster starts at 1001 ms and stores its first video frame 12 ms earlier.
        #expect(frames.filter { $0.track == 1 }.map { $0.timestamp / 1_000_000 } == Self.videoPTS)
        let audioFrames = frames.filter { $0.track == 2 }
        #expect(audioFrames.map { $0.timestamp / 1_000_000 - 21 } == Self.vorbisPTS)
        #expect(audioFrames.last?.discardPadding == 2_666_667)
        #expect(try reader.scanDuration() == 1_021_000_000)
    }

    // The laced file holds the same packets as vp9-vorbis.mkv, grouped into Xiph- and EBML-laced blocks.
    @Test func lacedBlocksSplitIntoTheOriginalPackets() throws {
        let original = try readAll(WebMReader(url: fixture("vp9-vorbis.mkv"))).filter { $0.track == 2 }
        let laced = try readAll(WebMReader(url: fixture("vp9-vorbis-laced.mkv"))).filter { $0.track == 2 }
        #expect(laced.map(\.data) == original.map(\.data))
        #expect(laced.allSatisfy { $0.isKeyframe })
        let firstOfEachLace = Set(laced.map(\.timestamp)).intersection(original.map(\.timestamp))
        #expect(firstOfEachLace.count >= 12)
        #expect(zip(laced, laced.dropFirst()).allSatisfy { $0.timestamp <= $1.timestamp })
    }

    // A browser recording: unknown-size Segment and Clusters, no SeekHead, Cues, Duration or DefaultDuration. It was
    // muxed from the same encoder output as vp9-opus.webm.
    @Test func mediaRecorderLayoutYieldsTheSameFrames() throws {
        let reader = try WebMReader(url: fixture("recorder.webm"))
        #expect(reader.duration == nil)
        #expect(reader.tracks.allSatisfy { $0.defaultDuration == nil })
        let frames = try readAll(reader)
        let reference = try readAll(WebMReader(url: fixture("vp9-opus.webm")))
        #expect(frames.map(\.data) == reference.map(\.data))
        #expect(frames.map(\.timestamp) == reference.map(\.timestamp))
        #expect(frames.map(\.isKeyframe) == reference.map(\.isKeyframe))
        #expect(frames.filter { $0.duration != nil }.count == 1)
        #expect(try reader.scanDuration() == 1_008_000_000)
    }

    // A recording cut off mid-write yields whole frames up to the cut and then ends.
    @Test func truncatedRecordingEndsAfterTheLastWholeFrame() throws {
        let whole = try Data(contentsOf: fixture("recorder.webm"))
        let reference = try readAll(WebMReader(url: fixture("recorder.webm")))
        let firstCluster = try #require(whole.firstRange(of: Data([0x1F, 0x43, 0xB6, 0x75]))).lowerBound
        for cut in stride(from: firstCluster, to: whole.count, by: 41) {
            let frames = try withFile(Array(whole.prefix(cut))) { try readAll(WebMReader(url: $0)) }
            #expect(frames.count < reference.count)
            #expect(frames == Array(reference.prefix(frames.count)), "cut at \(cut)")
        }
        try withFile(Array(whole.prefix(firstCluster - 20))) { url in
            #expect(throws: WebMError.truncated) { try WebMReader(url: url) }
        }
    }
}
