import MessageStore
import XCTest
@testable import HausXMPP

// Pin a Chat and Settings › Pinned Chats.
@MainActor
final class PinManagementTests: XCTestCase {
    private let account = "me@example.org"

    private func chat(_ id: String, pin: Int? = nil, at minutes: Double?) -> ChatSummary {
        var chat = ChatSummary(id: id, title: id, preview: "", pinOrder: pin, lastMessageAt: minutes.map { Date(timeIntervalSince1970: $0 * 60) })
        chat.isNoteToSelf = id == account
        return chat
    }

    // Only unpinned chats, newest first, narrowed by the chat list's search, which finds Note to Self by its words.
    func testThePickerOffersUnpinnedChatsNewestFirstAndSearches() {
        let chats = [chat("old@example.org", at: 1), chat("pinned@example.org", pin: 0, at: 9), chat("new@example.org", at: 8),
                     chat(account, at: 5), chat("quiet@example.org", at: nil)]
        XCTAssertEqual(PinnedChatsPage.candidates(chats, query: "", accountID: account).map(\.id),
                       ["new@example.org", account, "old@example.org", "quiet@example.org"])
        XCTAssertEqual(PinnedChatsPage.candidates(chats, query: " notes ", accountID: account).map(\.id), [account])
        XCTAssertEqual(PinnedChatsPage.candidates(chats, query: "old", accountID: account).map(\.id), ["old@example.org"])
        XCTAssertEqual(PinnedChatsPage.candidates(chats, query: "pinned", accountID: account).map(\.id), [], "a pinned chat is never offered")
    }

    // Add Chat goes at the limit, and the page and the Settings row say how many are pinned.
    func testTheLimitHidesAddChatAndTheCountsReadAsPinned() {
        XCTAssertTrue(PinnedChatsPage.showsAddChat(count: PinLimit.max - 1))
        XCTAssertFalse(PinnedChatsPage.showsAddChat(count: PinLimit.max))
        XCTAssertEqual(PinnedChatsPage.countLabel(3), "3 of 9")
        XCTAssertEqual(PinnedChatsPage.settingsValue(0), "None")
        XCTAssertEqual(PinnedChatsPage.settingsValue(3), "3")
    }

    func testEachRowSaysWhoTheChatIsWith() {
        XCTAssertEqual(PinnedChatsPage.detail(for: chat(account, at: nil), memberCount: nil), "Only you")
        XCTAssertEqual(PinnedChatsPage.detail(for: chat("club@rooms.example.org", at: nil), memberCount: 8), "8 members")
        XCTAssertEqual(PinnedChatsPage.detail(for: chat("club@rooms.example.org", at: nil), memberCount: 1), "1 member")
        XCTAssertEqual(PinnedChatsPage.detail(for: chat("club@rooms.example.org", at: nil), memberCount: nil), "club@rooms.example.org")
        XCTAssertEqual(PinnedChatsPage.detail(for: chat("maya@example.org", at: nil), memberCount: nil), "maya@example.org")
    }
}
