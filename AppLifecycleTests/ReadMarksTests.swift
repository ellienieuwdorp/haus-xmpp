import MessageStore
import XCTest
@testable import HausXMPP

@MainActor final class ReadMarksTests: XCTestCase {
    private func message(_ id: String, unreadable: UnreadableReason? = nil, outgoing: Bool = false, profile: String? = "modern") -> StoredMessage {
        StoredMessage(id: id, accountID: "me", chatID: "peer", senderID: outgoing ? "me" : "peer", body: id, isOutgoing: outgoing,
                      encryptionProfile: profile, unreadableReason: unreadable)
    }

    // A marker covers everything before it, and a placeholder has no wire ID to name.
    func testThePeersMarkerNamesTheNewestReadableMessageSeen() {
        let messages = [message("older"), message("readable"), message("own", outgoing: true), message("placeholder", unreadable: .notForThisDevice)]
        XCTAssertEqual(ReadMarks.Seen(messages[3], in: messages).markerID, "readable")
        XCTAssertEqual(ReadMarks.Seen(messages[0], in: messages[...0]).markerID, "older")
        let plain = [message("encrypted"), message("plain", profile: nil)]
        XCTAssertNil(ReadMarks.Seen(plain[1], in: plain).markerID)
    }

    // A scroll past rows announces the first at once and the rest together; closing the chat does not wait.
    func testAScrollAnnouncesOnceAnIntervalAndAFlushAtOnce() async {
        let clock = ManualClock()
        var recorded: [String] = [], announced: [String] = []
        var step = expectation(description: "recorded")
        var announcement = expectation(description: "announced")
        let marks = ReadMarks(clock: clock, record: { recorded.append($0.messageID); defer { step.fulfill() }; return true },
                              announce: { announced.append($0.seen.messageID); announcement.fulfill() })
        func see(_ ids: String...) { for id in ids { marks.saw(ReadMarks.Seen(message(id), in: [message(id)])) } }

        see("a", "b", "c")
        await fulfillment(of: [step, announcement, clock.sleeps(1)], timeout: 60)
        XCTAssertEqual(recorded, ["c"], "rows seen in one go are one write")
        XCTAssertEqual(announced, ["c"])

        for id in ["d", "e"] {
            step = expectation(description: "recorded " + id)
            see(id)
            await fulfillment(of: [step], timeout: 60)
        }
        XCTAssertEqual(announced, ["c"], "within the interval")
        announcement = expectation(description: "interval over")
        clock.advance(by: ReadMarks.interval)
        await fulfillment(of: [announcement, clock.sleeps(2)], timeout: 60)
        XCTAssertEqual(announced, ["c", "e"])

        step = expectation(description: "recorded f")
        see("f")
        await fulfillment(of: [step], timeout: 60)
        announcement = expectation(description: "flushed")
        marks.flush()
        XCTAssertEqual(announced, ["c", "e", "f"])
        await fulfillment(of: [announcement], timeout: 60)
        clock.advance(by: ReadMarks.interval)
    }
}
