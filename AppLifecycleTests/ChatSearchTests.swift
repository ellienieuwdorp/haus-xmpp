import MessageStore
import XCTest
import XMPPProtocol
@testable import HausXMPP

final class ChatSearchTests: XCTestCase {
    private let me = "me@example.org", river = "river@example.org"
    private let tracker = LastSeenTracker()

    private func people(_ query: String = "", excluding chats: Set<String> = [], blocked: XMPPBlocklist = XMPPBlocklist()) -> [String] {
        let names = PeerNames(contacts: [river: "Zoë García", "brook@example.org": "Zoë García"])
        return ChatSearch(query).contacts(in: tracker, account: me, names: names, excluding: chats, blocked: blocked).map(\.id)
    }

    func testNamesakesKeepTheirAddressesAndAnExistingChatAppearsOnce() {
        let brook = "brook@example.org"
        tracker.applyRoster([.init(jid: river, subscription: .to), .init(jid: brook, subscription: .both)], replacesAll: true)
        XCTAssertEqual(people("  ZOE garcia "), [brook, river])
        XCTAssertEqual(people("RIV"), [river])
        XCTAssertEqual(people("zoë", excluding: [brook]), [river])
        let chat = ChatSummary(id: brook, title: "Zoë García", preview: "", isPinned: false)
        XCTAssertEqual(ChatSearch("garcia").chats(in: [chat]).map(\.id), [brook])
        XCTAssertEqual(ChatSearch(" BROOK@EXAMPLE.ORG. ").chats(in: [chat]).map(\.id), [brook])
    }

    func testOnlyContactsTheAccountChoseAreSuggested() {
        tracker.applyRoster([.init(jid: me, subscription: .both), .init(jid: river, subscription: .both),
                             .init(jid: "other@example.org", subscription: .from), .init(jid: "none@example.org", subscription: .none),
                             .init(jid: "asked@example.org", subscription: .none, askPending: true)], replacesAll: true)
        XCTAssertEqual(people(), ["asked@example.org", river])
        XCTAssertEqual(people(blocked: XMPPBlocklist([river])), ["asked@example.org"])
        XCTAssertTrue(people(blocked: XMPPBlocklist(["example.org"])).isEmpty)
        XCTAssertEqual(people("zoe"), [river])
    }

    func testSavedNamesNeverResurrectRemovedOrDisconnectedContacts() {
        let item = XMPPRosterItem(jid: river, subscription: .both)
        tracker.applyRoster([item], replacesAll: true)
        XCTAssertEqual(people(), [river])
        tracker.applyRoster([.init(jid: river, subscription: .remove)], replacesAll: false)
        XCTAssertTrue(people().isEmpty)
        tracker.applyRoster([item], replacesAll: false)
        XCTAssertEqual(people(), [river])
        tracker.applyRoster([], replacesAll: true)
        XCTAssertTrue(people().isEmpty)
        tracker.applyRoster([item], replacesAll: true)
        tracker.resetConnection()
        XCTAssertTrue(people().isEmpty)
    }

    @MainActor func testSearchCountClaimsTheChatOnlyWhenAllOfItIsHereAndLeavesEmptyResultsToTheNotice() {
        XCTAssertNil(ConversationPresenter.searchSummary(matches: 0, isWholeHistory: true))
        XCTAssertEqual(ConversationPresenter.searchSummary(matches: 1, isWholeHistory: true), "1 message found")
        XCTAssertEqual(ConversationPresenter.searchSummary(matches: 1500, isWholeHistory: true), "\(1500.formatted()) messages found")
        XCTAssertEqual(ConversationPresenter.searchSummary(matches: 2, isWholeHistory: false), "2 found on this \(ThisDevice.noun)")
    }

    // The Mac test host starts no model.
    #if os(iOS)
    @MainActor func testAKnownRoomsAddressNeverStartsADirectChat() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try MessageStore(url: directory.appending(path: "messages.sqlite"))
        let model = AppModel.synthetic(account: me), room = "team@rooms.example.org"
        model.store = store
        model.roomRejoining(room, members: [me, river])
        let opened = await model.createChat("Team@Rooms.example.org"), started = await model.createChat(river)
        let chats = try await store.chats(accountID: me).map(\.id)
        XCTAssertEqual([opened, started], [room, river])
        XCTAssertEqual(chats, [river])
        try await store.close()
        try FileManager.default.removeItem(at: directory)
    }
    #endif

    func testOnlyCompleteBareAddressesCanStartANewChat() {
        XCTAssertEqual(ChatSearch("  River@EXAMPLE.ORG. ").address, river)
        for text in ["", "Zoë García", "@", "river@", "a b@example.org", "example.org", river + "/phone"] {
            XCTAssertNil(ChatSearch(text).address, text)
        }
    }
}
