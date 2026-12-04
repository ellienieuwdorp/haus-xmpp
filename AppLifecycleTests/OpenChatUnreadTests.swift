import MessageStore
import XCTest
@testable import HausXMPP

@MainActor final class OpenChatUnreadTests: XCTestCase {
    private let unread = OpenChatUnread()

    // A load of `ids`, all received, whose first unread message is `first`; the store finds the older of the two.
    private func load(_ ids: [String], first: String?, _ catchUp: OpenChatUnread.CatchUp = .finished, at uptime: Duration = .zero) {
        let messages = ids.map { StoredMessage(id: $0, accountID: "me", chatID: "peer", senderID: "peer", body: $0) }
        let oldest = ids.first { $0 == first || $0 == unread.boundary }
        unread.loaded(OpenChatUnread.Load(asked: unread.boundary, oldest: oldest, firstUnread: first, messages: messages,
                                          catchUp: catchUp, uptime: uptime))
    }

    private func open(firstUnread: String?) {
        unread.closed()
        unread.opened(firstUnread: firstUnread, count: 0)
        XCTAssertFalse(unread.setReading(true, newestReceived: nil), "opening is not a return")
    }

    func testReadingNeverMovesTheBoundaryAndOlderUnreadArrivingLateDoes() {
        open(firstUnread: "c")
        load(["a", "c", "d"], first: "c")
        load(["a", "c", "d"], first: "d")
        load(["a", "c", "d"], first: nil)
        XCTAssertEqual(unread.firstID, "c")
        load(["a", "b", "c", "d"], first: "b")
        XCTAssertEqual(unread.firstID, "b")
        load(["c", "d", "e"], first: nil)
        unread.closed()
        XCTAssertNil(unread.firstID)
    }

    func testTheFirstLoadCorrectsAChatListThatWasBehind() {
        open(firstUnread: "a")
        load(["a", "b", "c"], first: "c")
        XCTAssertEqual(unread.firstID, "c", "the rest was read on another device")
        open(firstUnread: "a")
        load(["a", "b"], first: nil)
        XCTAssertNil(unread.firstID)
    }

    // The chat list was behind: the boundary comes with the catch-up, which holds the list at it. Afterwards a live
    // message gets no divider.
    func testACatchUpCapturesWhatItBringsAndALiveMessageIsNotUnread() {
        open(firstUnread: nil)
        load(["a"], first: nil, .offline)
        load(["a", "b"], first: "b", .running)
        XCTAssertEqual(unread.firstID, "b")
        XCTAssertTrue(unread.holdsNewest)
        load(["a", "b", "c"], first: nil, .finished)
        XCTAssertTrue(unread.holdsNewest, "the last load of the catch-up is still part of it")
        load(["a", "b", "c", "d"], first: "d")
        XCTAssertFalse(unread.holdsNewest)

        open(firstUnread: nil)
        load(["a"], first: nil)
        load(["a", "b"], first: "b")
        XCTAssertNil(unread.firstID)
    }

    func testACatchUpThatNeverEndsStopsHoldingTheNewest() {
        open(firstUnread: nil)
        load(["a"], first: nil, .offline, at: .seconds(600))
        load(["a"], first: nil, .running, at: .seconds(601))
        load(["a", "b"], first: "b", .running, at: .seconds(601) + OpenChatUnread.catchUpLimit)
        XCTAssertNil(unread.firstID, "counted from the stream coming online")
        XCTAssertFalse(unread.holdsNewest)
    }

    func testMessagesThatCameWhileNotReadingMoveTheDividerToThem() {
        open(firstUnread: "a")
        load(["a", "b"], first: "a")
        XCTAssertFalse(unread.setReading(false, newestReceived: "b"))
        load(["a", "b"], first: nil)
        XCTAssertEqual(unread.firstID, "a", "nothing came in")
        XCTAssertTrue(unread.setReading(true, newestReceived: "b"))
        load(["a", "b", "c", "d"], first: "c", .running)
        XCTAssertEqual(unread.firstID, "c")
        XCTAssertTrue(unread.holdsNewest)
        load(["a", "b", "c", "d", "e"], first: "e", .finished)
        XCTAssertEqual(unread.firstID, "c")
    }

    func testOwnMessageTakesTheDividerAwayFromWhatCameBeforeIt() {
        open(firstUnread: "b")
        load(["a", "b"], first: "b", .running)
        unread.messageSent()
        XCTAssertEqual(unread.firstID, "b", "gone in the update that shows the message")
        load(["a", "b"], first: "b", .running)
        load(["a", "b"], first: "b", .running)
        XCTAssertNil(unread.firstID)
        load(["a", "b", "c"], first: "c", .finished)
        XCTAssertEqual(unread.firstID, "c", "what the catch-up still brings was not read")
    }

    func testAJumpReadsNothingWhileUnreadMessagesAreAboveTheScreen() {
        unread.opened(firstUnread: "c", count: 3)
        XCTAssertTrue(unread.reads { $0 == "c" }, "reading on without a jump")
        for end in [unread.wentToNewest, unread.messageSent, { _ = self.unread.reads { _ in false } }] {
            unread.jump()
            XCTAssertFalse(unread.reads { _ in false }, "still on its way")
            unread.landed()
            XCTAssertFalse(unread.reads { $0 == "c" })
            end()
            XCTAssertTrue(unread.reads { $0 == "c" })
        }
        unread.jump()
        unread.landed()
        unread.counted(0, from: nil)
        XCTAssertTrue(unread.reads { _ in true }, "read on another device")
    }

    // A model with its own store: 150 unread messages, more than a page, opened, read in part and closed.
    func testOpeningReachesTheFirstUnreadMessageAndReadingGoesForward() async throws {
        let account = "synthetic@example.org", chat = "peer@example.org"
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try MessageStore(url: directory.appending(path: "messages.sqlite"))
        try await store.upsertChat(accountID: account, chatID: chat, title: "Peer")
        for index in 1...250 {
            try await store.insertMessage(StoredMessage(id: "m\(index)", accountID: account, chatID: chat, senderID: chat, body: "\(index)",
                                                        sentAt: Date(timeIntervalSince1970: Double(index))))
        }
        try await store.markRead(accountID: account, chatID: chat, throughMessageID: "m100")
        let model = AppModel.synthetic(account: account)
        model.store = store
        await model.refresh()
        model.prepareChat(chat)
        XCTAssertEqual(model.openUnread.firstID, "m101", "known before the first load")
        await model.openChat(chat)
        XCTAssertEqual(model.messages.first?.id, "m51", "some of what precedes it")

        func read(_ id: String) async throws -> Bool {
            await model.recordRead(ReadMarks.Seen(try XCTUnwrap(model.messages.first { $0.id == id }), in: model.messages))
        }
        let forward = try await read("m120"), back = try await read("m110")
        XCTAssertEqual([forward, back], [true, false])
        XCTAssertEqual(model.openUnread.count, 130)
        await model.refresh()
        XCTAssertEqual(model.openUnread.firstID, "m101")
        model.closeChat(chat)
        XCTAssertNil(model.openUnread.firstID)
        try await store.close()
        try FileManager.default.removeItem(at: directory)
    }
}

private extension AppModel {
    // Signed in as far as the store is concerned; the host app's saved account is put back at once.
    static func synthetic(account: String) -> AppModel {
        let preferences = AppModel().preferences, saved = preferences.string(forKey: "lastAccount")
        preferences.set(account, forKey: "lastAccount")
        defer { preferences.set(saved, forKey: "lastAccount") }
        return AppModel()
    }
}
