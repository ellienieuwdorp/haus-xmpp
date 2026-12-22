import MessageStore
import XCTest
@testable import HausXMPP

// The iPhone list, the Mac sidebar and the Mac's Go to Chat (⌘1 to ⌘9) share this order.
final class ChatListOrderTests: XCTestCase {
    private func chat(_ id: String, pinned: Bool = false, at minutes: Double?) -> ChatSummary {
        ChatSummary(id: id, title: id, preview: "", isPinned: pinned, lastMessageAt: minutes.map { Date(timeIntervalSince1970: $0 * 60) })
    }

    func testPinnedFirstThenNewestWithTiesInStoreOrder() {
        let chats = [chat("old", at: 1), chat("quiet", at: nil), chat("pinnedOld", pinned: true, at: 2), chat("new", at: 9),
                     chat("tieA", at: 5), chat("pinnedNew", pinned: true, at: 8), chat("tieB", at: 5)]
        XCTAssertEqual(ChatListOrder.sorted(chats).map(\.id), ["pinnedNew", "pinnedOld", "new", "tieA", "tieB", "old", "quiet"])
    }

    // A row saying that an encrypted message needs attention shows that message's time, and never an older one's status.
    func testAChatWithHeldMessagesIsSortedAndMarkedByThem() {
        let arrived = Date(timeIntervalSince1970: 7 * 60)
        var request = chat("stranger", at: nil), answered = chat("answered", at: 2)
        request.isRequest = true
        (answered.lastMessageIsOutgoing, answered.unreadCount) = (true, 0)
        request = request.holding(HeldMessages(count: 2, newestAt: arrived))
        answered = answered.holding(HeldMessages(count: 1, newestAt: arrived))
        XCTAssertEqual(ChatListOrder.sorted([chat("old", at: 1), chat("new", at: 9), request]).map(\.id), ["new", "stranger", "old"])
        XCTAssertEqual(request.newCount, 2, "nothing can read a stranger's message before the user decides")
        XCTAssertEqual(answered.newCount, 0)
        XCTAssertEqual(answered.lastMessageAt, arrived)
        XCTAssertFalse(answered.lastMessageIsOutgoing)
        XCTAssertEqual(chat("later", at: 9).holding(HeldMessages(count: 1, newestAt: arrived)).lastMessageAt, Date(timeIntervalSince1970: 9 * 60))
    }

    func testNeighbourWrapsAroundAndStartsAtAnEnd() {
        let ids = ["a", "b", "c"]
        XCTAssertEqual(ChatListOrder.neighbour(of: "a", in: ids, forward: true), "b")
        XCTAssertEqual(ChatListOrder.neighbour(of: "c", in: ids, forward: true), "a")
        XCTAssertEqual(ChatListOrder.neighbour(of: "a", in: ids, forward: false), "c")
        XCTAssertEqual(ChatListOrder.neighbour(of: "b", in: ids, forward: false), "a")
        // Nothing selected, or a chat no longer listed: the first going forward, the last going back.
        XCTAssertEqual(ChatListOrder.neighbour(of: nil, in: ids, forward: true), "a")
        XCTAssertEqual(ChatListOrder.neighbour(of: "gone", in: ids, forward: false), "c")
        XCTAssertEqual(ChatListOrder.neighbour(of: "a", in: ["a"], forward: true), "a")
        XCTAssertNil(ChatListOrder.neighbour(of: nil, in: [], forward: true))
    }

    @MainActor
    func testRowTimesAreShortOnScreenAndLongForVoiceOver() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Amsterdam"))
        let locale = Locale(identifier: "en_GB"), now = Date(timeIntervalSince1970: 1_790_582_400) // Monday 28 September 2026, 10:00
        let cases: [(seconds: TimeInterval, visible: String, spoken: String, line: UInt)] = [
            (1_790_577_000, "8:30", "8:30", #line),
            (1_790_510_700, "Yesterday", "Yesterday at 14:05", #line),
            (1_790_330_400, "Fri", "Friday", #line),
            (1_789_984_800, "21/09", "21 September", #line),
            (1_763_722_800, "21/11", "21 November 2025", #line),
        ]
        for c in cases {
            let date = Date(timeIntervalSince1970: c.seconds)
            XCTAssertEqual(ChatRow.timeLabel(date, now: now, calendar: calendar, locale: locale), c.visible, line: c.line)
            XCTAssertEqual(ChatRow.timeLabel(date, now: now, calendar: calendar, locale: locale, spoken: true), c.spoken, line: c.line)
        }
    }

    // Joining a chat opens what its request held, once: by accepting, by writing to someone declined before (the list hid
    // that chat), or because the sender is a contact. One stored only after that opens too, also once.
    func testHeldMessagesOpenWhenTheUserJoinsAChat() {
        var pending = chat("accepted", at: 1)
        pending.isRequest = true
        let held = HeldMessages(count: 1), shown = [pending.holding(held), chat("late", at: 1), chat("waiting", at: 1).holding(held)]
        let senders = AppModel.sendersToOpen(["accepted", "hidden", "late", "waiting", "quiet", "room"], shown: shown,
                                             retained: ["accepted", "hidden", "late", "waiting", "stranger", "room"],
                                             held: ["accepted": held, "late": held, "waiting": held, "room": held], rooms: ["room"])
        XCTAssertEqual(senders, ["accepted", "hidden", "late"])
    }
}
