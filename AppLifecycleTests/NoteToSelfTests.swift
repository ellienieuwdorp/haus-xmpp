import MessageStore
import MessagingCore
import XCTest
@testable import HausXMPP

// The account's own chat is a direct chat with the account's bare JID, named Note to Self everywhere.
@MainActor
final class NoteToSelfTests: XCTestCase {
    private let account = "me@example.org"

    func testOnlyTheAccountsOwnChatIsNoteToSelf() {
        XCTAssertTrue(NoteToSelf.isSelfChat(account, accountID: account))
        XCTAssertFalse(NoteToSelf.isSelfChat("alex@example.org", accountID: account))
        XCTAssertFalse(NoteToSelf.isSelfChat("me@rooms.example.org", accountID: account))
        XCTAssertFalse(NoteToSelf.isSelfChat("", accountID: ""), "no account, no self chat")
        XCTAssertTrue(NoteToSelf.isOwnAddress("  Me@Example.org ", accountID: account), "typing the own address opens it")
        XCTAssertFalse(NoteToSelf.isOwnAddress("me@example.org/phone", accountID: account))
    }

    // Never the local part: the stored title is the account's address, and a contact name never replaces it.
    func testItIsNamedNoteToSelfAndFoundByItsWords() {
        var note = ChatSummary(id: account, title: account, preview: "", isPinned: false)
        note.contactName = "Me Myself"
        note.isNoteToSelf = true
        XCTAssertEqual(note.displayTitle, "Note to Self")
        for query in ["note", "Notes", "self", "Sélf", "me@example", "example.org", "Note to"] {
            XCTAssertTrue(note.matches(query, accountID: account), query)
        }
        XCTAssertFalse(note.matches("alex", accountID: account))
        let alex = ChatSummary(id: "alex@example.org", title: "alex@example.org", preview: "", isPinned: false)
        XCTAssertEqual(alex.displayTitle, "alex")
        XCTAssertFalse(alex.matches("notes", accountID: account), "only Note to Self answers to its words")
    }

    // The account's own chat is listed as Note to Self with its own picture, never a contact's, found by its words and the
    // account's address, and stays selectable with no other own device.
    func testThePickerListsAndFindsNoteToSelf() {
        let photo = String(repeating: "b", count: 40)
        let link = ContactLink(accountID: "me@x", jid: "me@x", contactIdentifier: "C-1", source: .picker, displayName: "Me Myself",
                               imageHash: photo, isReachable: false)
        var note = ShareRules.chat(id: "me@x", storedTitle: "me@x", isGroup: false, isPinned: false, verifiedAvatarHash: photo,
                                   lastActivity: Date(timeIntervalSince1970: 5), link: link, accountID: "me@x")
        XCTAssertTrue(note.isNoteToSelf)
        XCTAssertEqual(note.displayTitle, NoteToSelf.title)
        XCTAssertNil(note.avatarHash)
        func chat(_ id: String, at seconds: TimeInterval) -> ShareRules.Chat {
            ShareRules.Chat(id: id, title: id, isGroup: false, isPinned: false, avatarHash: nil,
                            lastActivity: Date(timeIntervalSince1970: seconds), encryption: .encrypted(verified: false))
        }
        let others = [chat("bob@x", at: 10), chat("carol@x", at: 1)]
        XCTAssertEqual(ShareRules.listed(others + [note], search: "").map(\.id), ["bob@x", "me@x", "carol@x"])
        for query in ["note", "Notes", "SELF", "me@x", "Note to"] {
            XCTAssertEqual(ShareRules.listed(others + [note], search: query).map(\.id), ["me@x"], query)
        }
        XCTAssertFalse(ShareRules.chat(id: "bob@x", storedTitle: "bob@x", isGroup: false, isPinned: false, verifiedAvatarHash: nil,
                                       lastActivity: nil, link: nil, accountID: "me@x").isNoteToSelf)
        note = ShareRules.Chat(id: note.id, title: note.title, isGroup: false, isPinned: false, avatarHash: nil, lastActivity: nil,
                               encryption: .thisDeviceOnly, isNoteToSelf: true)
        XCTAssertNil(ShareRules.unavailableReason(note, hasFiles: true, filesAccepted: true, isBlocked: false))
        let donated = SuggestedConversation.outgoing(accountID: "me@x", chatID: "me@x", title: "me@x", avatarHash: photo, roomMembers: nil,
                                                     titles: [:], links: ["me@x": link])
        XCTAssertEqual(donated.recipients.map(\.displayName), [NoteToSelf.title])
        XCTAssertNil(donated.recipients.first?.avatarHash)
        XCTAssertNil(donated.recipients.first?.contactIdentifier)
    }
}
