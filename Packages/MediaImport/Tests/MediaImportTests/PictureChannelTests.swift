import CoreMedia
import CoreVideo
import Testing
@testable import MediaImport

struct PictureChannelTests {
    @Test func picturesArriveInOrderThenTheEnd() async throws {
        let channel = PictureChannel(capacity: 1)
        let pictures = try (0..<4).map(picture)
        let sender = Task {
            for picture in pictures { #expect(await channel.send(picture)) }
            channel.finish()
        }
        var times: [Int64] = []
        while let picture = await channel.next() { times.append(picture.presentationTime.value) }
        await sender.value
        #expect(times == [0, 1, 2, 3])
    }

    // The writing side failing must not leave the decoding side waiting for room.
    @Test func closingTurnsAwayAWaitingSenderAndEndsTheReceiver() async throws {
        let channel = PictureChannel(capacity: 1)
        #expect(await channel.send(try picture(0)))
        let full = try picture(1)
        let waiting = Task { await channel.send(full) }
        channel.close()
        #expect(await waiting.value == false)
        #expect(await channel.next() == nil)
    }
}

private func picture(_ time: Int) throws -> DecodedVideoFrame {
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
    return DecodedVideoFrame(pixelBuffer: try #require(buffer), presentationTime: CMTime(value: Int64(time), timescale: 1),
                             colour: VideoColour())
}
