import XCTest
@testable import HausXMPP

// Which messages share an album, and how its tiles fill it. `AlbumCellTests` and `MacAlbumCellTests` check the tiles.
final class TimelineAlbumTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_789_380_000)

    private func photo(_ id: String, at seconds: TimeInterval, outgoing: Bool = false, author: String? = nil, body: String = "") -> TimelineMessage {
        var message = text(id, at: seconds, body, outgoing: outgoing)
        message.author = author
        message.attachment = TimelineAttachment(name: "p.jpg", mediaType: "image/jpeg", size: 1_000, width: 1200, height: 900)
        return message
    }

    private func text(_ id: String, at seconds: TimeInterval, _ body: String = "From the lake", outgoing: Bool = false) -> TimelineMessage {
        TimelineMessage(id: id, body: body, isOutgoing: outgoing, isStarred: false, sentAt: start.addingTimeInterval(seconds))
    }

    private func albums(_ messages: [TimelineMessage], firstUnreadID: String? = nil) -> [[String]] {
        TimelineItems.rows(for: messages, firstUnreadID: firstUnreadID, albums: true).map { $0.tiles.map(\.message.id) }
    }

    // Only own messages say how this chat sends, one still to be sealed says nothing yet, and search shows no divider.
    func testTheFirstOwnMessageInOlderEncryptionIsMarkedAfterANewerOne() {
        func message(_ index: Int, _ older: Bool?, outgoing: Bool = true, result: Bool = false) -> TimelineMessage {
            var message = text("\(index)", at: Double(index), outgoing: outgoing)
            message.usesOlderEncryption = older
            message.isResult = result
            return message
        }
        func marked(_ messages: [TimelineMessage]) -> [String] {
            TimelineItems.rows(for: messages, firstUnreadID: nil, albums: true).filter { $0.divider == "Switched to Older Encryption" }.map(\.message.id)
        }
        XCTAssertEqual(marked([message(0, false), message(1, true, outgoing: false), message(2, nil), message(3, true), message(4, true)]), ["3"])
        XCTAssertEqual(marked([message(0, true), message(1, false), message(2, false)]), [], "always older, then newer")
        XCTAssertEqual(marked([message(0, false, result: true), message(1, true, result: true)]), [])
    }

    func testPhotosOfOneSenderEachWithinAMinuteOfTheLastShareAnAlbum() {
        XCTAssertEqual(albums([photo("a", at: 0), photo("b", at: 60), photo("c", at: 120)]), [["a", "b", "c"]], "the pause counts from the last one")
        XCTAssertEqual(albums([photo("a", at: 0), photo("b", at: 61)]), [["a"], ["b"]], "too late")
        XCTAssertEqual(albums([photo("a", at: 0), photo("b", at: 5, outgoing: true)]), [["a"], ["b"]], "another sender")
        XCTAssertEqual(albums([photo("a", at: 0, author: "Alex"), photo("b", at: 5, author: "Maya")]), [["a"], ["b"]], "another member of the group")
        XCTAssertEqual(albums([photo("a", at: 0), photo("b", at: 5, body: "The pier"), photo("c", at: 10)]), [["a"], ["b"], ["c"]], "one with its own text")
        XCTAssertEqual(albums([photo("a", at: 0), photo("b", at: 5), photo("c", at: 10)], firstUnreadID: "b"), [["a"], ["b", "c"]], "the unread divider")
        let many = (0..<12).map { photo("\($0)", at: Double($0)) }
        XCTAssertEqual(albums(many).map(\.count), [TimelineAlbum.mostTiles, 2])
    }

    func testOnlyTheTextRightAfterAnAlbumIsItsCaption() {
        func captions(_ messages: [TimelineMessage]) -> [String] {
            TimelineItems.rows(for: messages, albums: true).filter(\.isCaption).map(\.message.id)
        }
        XCTAssertEqual(captions([photo("a", at: 0), photo("b", at: 5), text("c", at: 30), text("d", at: 31)]), ["c"])
        XCTAssertEqual(captions([photo("a", at: 0), photo("b", at: 5), text("c", at: 90)]), [])
        XCTAssertEqual(captions([photo("a", at: 0), text("c", at: 5)]), [], "one photo is no album")
        var answer = text("c", at: 10)
        answer.reply = TimelineReply(author: "Maya", body: "Coming?")
        XCTAssertEqual(captions([photo("a", at: 0), photo("b", at: 5), answer]), [], "an answer to another message")
    }

    // No gap, overlap or tile outside the album, at every size; the last line never holds three, so the time fits.
    func testTilesFillTheAlbumsWidth() {
        for count in 2...TimelineAlbum.mostTiles {
            let grid = AlbumGrid(count: count), frames = grid.frames(width: 280) { _ in 0 }
            XCTAssertEqual(frames.count, count)
            XCTAssertLessThanOrEqual(grid.lines.last?.count ?? 3, 2, "\(count)")
            for line in grid.lines {
                XCTAssertEqual(frames[line.lowerBound].minX, 0, "\(count)")
                XCTAssertEqual(frames[line.upperBound - 1].maxX, 280, "\(count)")
            }
            for (first, second) in zip(frames, frames.dropFirst()) {
                XCTAssertFalse(first.intersects(second), "\(count)")
            }
        }
    }
}
