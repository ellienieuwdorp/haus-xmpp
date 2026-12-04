import Foundation
import XCTest
import MessageStore
import XMPPProtocol
@testable import OMEMO

@MainActor final class GroupUpdateTests: XCTestCase {
    private let roomID = "private@conference.localhost"

    // What the room returns to everyone for a queued message or update.
    private func reflected(_ id: String, _ prepared: PreparedGroupMessage, from sender: String, stanzaID: String? = nil) throws -> XMPPEncryptedGroupMessage {
        try XMPPEncryptedGroupMessage(id: id, room: roomID, occupant: roomID + "/nickname", sender: sender, envelope: prepared.envelope,
                                      provenance: .roomArchive, roomStanzaID: stanzaID, hasFallbackBody: true)
    }

    private func sent(_ update: String, by f: ServiceFixture, _ transport: GroupTransport) async throws -> XMPPEncryptedGroupMessage {
        let direct = try await f.a.prepareAvailableUpdates(account: f.alice, transport: f.aTransport)
        XCTAssertFalse(direct.messageIDs.contains(update), "room updates are sealed only against a checked membership")
        try await f.a.prepareGroupUpdate(account: f.alice, updateID: update, room: roomID, transport: transport)
        let prepared = try await f.a.outgoingGroupUpdateEnvelope(account: f.alice, updateID: update, room: roomID, transport: transport)
        return try reflected(update, prepared, from: f.alice)
    }

    func testTheRoomsArchiveCorrectsTheTimeOfALateDelivery() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let room = RoomFixture(), at = GroupTransport(base: f.aTransport, room: room), bt = GroupTransport(base: f.bTransport, room: room)
        try await f.aStore.upsertChat(accountID: f.alice, chatID: roomID, title: "Private group")
        _ = try await f.aStore.enqueueOutgoing(StoredMessage(id: "late", accountID: f.alice, chatID: roomID, senderID: f.alice, body: "Late", isOutgoing: true))
        try await f.a.prepareGroupMessage(account: f.alice, messageID: "late", room: roomID, transport: at)
        let prepared = try await f.a.outgoingGroupEnvelope(account: f.alice, messageID: "late", room: roomID, transport: at)
        let live = try XMPPEncryptedGroupMessage(id: "late", room: roomID, occupant: roomID + "/nickname", sender: f.alice, envelope: prepared.envelope,
                                                 roomStanzaID: "stanza-late", hasFallbackBody: true)
        _ = try await f.b.receiveGroup(account: f.bob, message: live, transport: bt)
        let sentAt = Date(timeIntervalSince1970: 1_790_000_000)
        try await f.bStore.recordEmptyArchive(accountID: f.bob, archiveID: roomID)
        let archived = try reflected("late", prepared, from: f.alice, stanzaID: "stanza-late")
        _ = try await f.b.receiveGroup(account: f.bob, message: archived, transport: bt, sentAt: sentAt)
        let stored = try await f.bStore.messages(accountID: f.bob, chatID: roomID)
        XCTAssertEqual(stored.map(\.sentAt), [sentAt])
        XCTAssertEqual(stored.map(\.timeSource), [.archive])
    }

    func testEditsAndRetractionsChangeTheOriginalEvenWhenTheyArriveFirst() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let room = RoomFixture(), at = GroupTransport(base: f.aTransport, room: room), bt = GroupTransport(base: f.bTransport, room: room)
        try await f.aStore.upsertChat(accountID: f.alice, chatID: roomID, title: "Private group")
        var entries: [XMPPEncryptedGroupMessage] = []
        for id in ["edited", "unsent"] {
            _ = try await f.aStore.enqueueOutgoing(StoredMessage(id: id, accountID: f.alice, chatID: roomID, senderID: f.alice, body: "Tpyo", isOutgoing: true))
            try await f.a.prepareGroupMessage(account: f.alice, messageID: id, room: roomID, transport: at)
            let prepared = try await f.a.outgoingGroupEnvelope(account: f.alice, messageID: id, room: roomID, transport: at)
            do { _ = try await f.a.queueCorrection(account: f.alice, chatID: roomID, messageID: id, body: "Typo"); XCTFail("No room assignment yet") }
            catch { XCTAssertEqual(error as? OMEMOError, .unsupportedMessageUpdate) }
            let entry = try reflected(id, prepared, from: f.alice, stanzaID: "stanza-" + id)
            _ = try await f.a.receiveGroup(account: f.alice, message: entry, transport: at)
            entries.append(entry)
        }
        let edit = try await f.a.queueCorrection(account: f.alice, chatID: roomID, messageID: "edited", body: "Typo")
        let retraction = try await f.a.queueRetraction(account: f.alice, chatID: roomID, messageID: "unsent")
        entries.insert(try await sent(edit, by: f, at), at: 0)
        entries.append(try await sent(retraction, by: f, at))
        for (index, entry) in (entries + entries).enumerated() {
            _ = try await f.b.receiveGroup(account: f.bob, message: entry, transport: bt, sentAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)))
        }
        for (store, account) in [(f.aStore, f.alice), (f.bStore, f.bob)] {
            let messages = try await store.messages(accountID: account, chatID: roomID)
            let events = try await store.eventsForChat(accountID: account, chatID: roomID, messageIDs: Set(messages.map(\.id)))
            let shown = messages.map { $0.applying(events[$0.id] ?? []) }
            XCTAssertEqual(shown.map(\.body), ["Typo", ""], account)
            XCTAssertEqual(shown.map(\.isRetracted), [false, true], account)
        }
        let unread = try await f.bStore.unreadCounts(accountID: f.bob)
        XCTAssertEqual(unread[roomID], 2)
        let alerts = try await f.bStore.pendingNotifications(accountID: f.bob).candidates
        XCTAssertEqual(alerts.compactMap { if case .message(let message) = $0.content { message.body } else { nil } }, ["Typo"])
        let pending = try await f.b.pendingConversations(account: f.bob)
        XCTAssertNil(pending[roomID])
    }

    func testAReplyNamesItsOriginalByTheRoomsID() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let room = RoomFixture(), at = GroupTransport(base: f.aTransport, room: room), bt = GroupTransport(base: f.bTransport, room: room)
        try await f.aStore.upsertChat(accountID: f.alice, chatID: roomID, title: "Private group")
        for id in ["original", "reply"] {
            let reference = id == "reply" ? try await f.aStore.reactionReference(accountID: f.alice, messageID: "original") : nil
            let reply = reference.map { MessageReply(messageID: "original", senderID: f.alice, body: "Never said", wireID: $0) }
            _ = try await f.aStore.enqueueOutgoing(StoredMessage(id: id, accountID: f.alice, chatID: roomID, senderID: f.alice, body: id,
                                                                   isOutgoing: true, reply: reply))
            try await f.a.prepareGroupMessage(account: f.alice, messageID: id, room: roomID, transport: at)
            let entry = try reflected(id, try await f.a.outgoingGroupEnvelope(account: f.alice, messageID: id, room: roomID, transport: at), from: f.alice,
                                      stanzaID: "stanza-" + id)
            _ = try await f.a.receiveGroup(account: f.alice, message: entry, transport: at)
            _ = try await f.b.receiveGroup(account: f.bob, message: entry, transport: bt)
        }
        let received = try await f.bStore.messages(accountID: f.bob, chatID: roomID)
        let original = try XCTUnwrap(received.first { $0.body == "original" }), reply = try XCTUnwrap(received.first { $0.body == "reply" })
        XCTAssertEqual(reply.reply?.wireID, "stanza-original")
        let linked = reply.quoting(from: ["stanza-original": original]).reply
        XCTAssertEqual(linked?.messageID, original.id)
        XCTAssertEqual(linked?.body, "original", "a quote cannot put words in someone's mouth")
    }

    func testAnUnsendNeverWrittenIsSealedAgainWhenTheRoomChanges() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let room = RoomFixture(), at = GroupTransport(base: f.aTransport, room: room), carol = "carol@localhost"
        try await f.aStore.upsertChat(accountID: f.alice, chatID: roomID, title: "Private group")
        _ = try await f.aStore.enqueueOutgoing(StoredMessage(id: "m", accountID: f.alice, chatID: roomID, senderID: f.alice, body: "Oops", isOutgoing: true))
        try await f.a.prepareGroupMessage(account: f.alice, messageID: "m", room: roomID, transport: at)
        let prepared = try await f.a.outgoingGroupEnvelope(account: f.alice, messageID: "m", room: roomID, transport: at)
        _ = try await f.a.receiveGroup(account: f.alice, message: reflected("m", prepared, from: f.alice, stanzaID: "stanza"), transport: at)
        let unsend = try await f.a.queueRetraction(account: f.alice, chatID: roomID, messageID: "m")
        try await f.a.prepareGroupUpdate(account: f.alice, updateID: unsend, room: roomID, transport: at)
        // The client found the room changed before it wrote anything.
        do {
            try await f.a.flushUpdates(account: f.alice, groupTransport: at) { _, _ in throw XMPPGroupError.membershipChanged }
            XCTFail("The send failed")
        } catch { XCTAssertEqual(error as? XMPPGroupError, .membershipChanged) }
        let c = OMEMOService(store: try f.openStore("carol.sqlite"), protection: f.protection)
        try await c.initialize(account: carol, transport: GroupTransport(base: TestTransport(account: carol, server: f.server), room: room))
        await room.setMembers([f.alice, f.bob, carol])
        for device in try await f.a.refreshGroupDevices(account: f.alice, room: roomID, transport: at).devices where device.active {
            try await f.a.setTrust(account: f.alice, deviceID: device.id, trust: .accepted)
        }
        try await f.a.prepareGroupUpdate(account: f.alice, updateID: unsend, room: roomID, transport: at)
        let sent = SentMembers()
        try await f.a.flushUpdates(account: f.alice, groupTransport: at) { _, update in
            if case .group(_, _, let members) = update { await sent.note(members) }
        }
        let members = await sent.members
        XCTAssertEqual(members, [f.alice, f.bob, carol])
    }
}

private actor SentMembers {
    private(set) var members: [String] = []
    func note(_ values: [String]) { members = values }
}
