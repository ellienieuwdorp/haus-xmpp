import Foundation
import XCTest
import MessageStore
import XMPPProtocol
@testable import OMEMO

// Group messages around a membership change, sent and received.
@MainActor final class GroupDeliveryTests: XCTestCase {
    private let roomID = "private@conference.localhost"

    private struct Member { let service: OMEMOService, store: MessageStore, transport: GroupTransport }

    private func member(_ jid: String, _ f: ServiceFixture, room: RoomFixture) async throws -> Member {
        let store = try f.openStore(jid + ".sqlite")
        try await store.acquireTransportOwnership()
        let member = Member(service: OMEMOService(store: store, protection: f.protection), store: store,
                            transport: GroupTransport(base: TestTransport(account: jid, server: f.server), room: room))
        try await member.service.initialize(account: jid, transport: member.transport)
        return member
    }

    private func acceptEveryone(_ service: OMEMOService, account: String, transport: GroupTransport) async throws {
        for device in try await service.refreshGroupDevices(account: account, room: roomID, transport: transport).devices where device.active {
            try await service.setTrust(account: account, deviceID: device.id, trust: .accepted)
        }
    }

    private func queue(_ body: String, from account: String, in store: MessageStore) async throws -> String {
        let message = StoredMessage(id: UUID().uuidString, accountID: account, chatID: roomID, senderID: account, body: body, isOutgoing: true)
        try await store.upsertChat(accountID: account, chatID: roomID, title: "Room")
        _ = try await store.enqueueOutgoing(message)
        return message.id
    }

    private func speak(_ body: String, as jid: String, _ member: Member) async throws -> XMPPEncryptedGroupMessage {
        try await acceptEveryone(member.service, account: jid, transport: member.transport)
        let id = try await queue(body, from: jid, in: member.store)
        try await member.service.prepareGroupMessage(account: jid, messageID: id, room: roomID, transport: member.transport)
        let prepared = try await member.service.outgoingGroupEnvelope(account: jid, messageID: id, room: roomID, transport: member.transport)
        var message = try XMPPEncryptedGroupMessage(id: id, room: roomID, occupant: roomID + "/" + jid, sender: jid, envelope: prepared.envelope,
                                                    hasFallbackBody: true)
        message.senderIsListed = false
        return message
    }

    // Two people are added while we are connected, and the second also has a device no room message can be encrypted to.
    // That never holds the first one's message.
    func testBothMembersAddedWhileConnectedAreHeardOnceTrusted() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let room = RoomFixture(), bt = GroupTransport(base: f.bTransport, room: room)
        try await acceptEveryone(f.b, account: f.bob, transport: bt)
        let carol = "carol@localhost", dave = "dave@localhost"
        await room.setMembers([f.alice, f.bob, carol])
        let first = try await speak("From Carol", as: carol, member(carol, f, room: room))
        await room.setMembers([f.alice, f.bob, carol, dave])
        let second = try await speak("From Dave", as: dave, member(dave, f, room: room))
        await f.server.publish(dave, [4_242], .legacy)
        for message in [first, second] {
            do { _ = try await f.b.receiveGroup(account: f.bob, message: message, transport: bt); XCTFail("A new member needs a trust decision") }
            catch { XCTAssertEqual(error as? OMEMOError, .trustRequired) }
        }
        for device in try await f.b.cachedGroupDevices(account: f.bob, room: roomID) where device.trust == .undecided {
            try await f.b.setTrust(account: f.bob, deviceID: device.id, trust: .accepted)
        }
        try await f.b.retryPendingIncoming(account: f.bob, transport: bt, reasons: [.trustPending])
        let bodies = try await f.bStore.messages(accountID: f.bob, chatID: roomID).map(\.body)
        XCTAssertEqual(Set(bodies), ["From Carol", "From Dave"])
    }

    // Asking for a review then means that nobody's keys are missing.
    func testMissingKeysAreReportedBeforeADeviceToReview() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let room = RoomFixture(), transport = GroupTransport(base: f.aTransport, room: room), carol = "carol@localhost"
        try await acceptEveryone(f.a, account: f.alice, transport: transport)
        let devices = try await f.a.cachedGroupDevices(account: f.alice, room: roomID)
        let bob = try XCTUnwrap(devices.first { $0.jid == f.bob })
        try await f.a.setTrust(account: f.alice, deviceID: bob.id, trust: .rejected)
        let id = try await queue("Hi", from: f.alice, in: f.aStore)
        for (members, expected) in [([f.alice, f.bob, carol], OMEMOError.membersWithoutKeys([carol])), ([f.alice, f.bob], .trustRequired)] {
            await room.setMembers(members)
            do { try await f.a.prepareGroupMessage(account: f.alice, messageID: id, room: roomID, transport: transport); XCTFail("Sealed for some members") }
            catch { XCTAssertEqual(error as? OMEMOError, expected) }
        }
    }

    // A trusted device and an old member list that still names its owner do not stand in for the room's current one.
    func testPresenceAloneNeverDecryptsAFormerMember() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let room = RoomFixture(), bt = GroupTransport(base: f.bTransport, room: room), carol = "carol@localhost"
        await room.setMembers([f.alice, f.bob, carol])
        let message = try await speak("Removed since", as: carol, member(carol, f, room: room))
        try await acceptEveryone(f.b, account: f.bob, transport: bt)
        await room.setMembers([f.alice, f.bob])
        do { _ = try await f.b.receiveGroup(account: f.bob, message: message, transport: bt); XCTFail("Carol is no member") }
        catch { XCTAssertEqual(error as? XMPPGroupError, .incompleteMembership) }
        try? await f.b.retryPendingIncoming(account: f.bob, transport: bt)
        let shown = try await f.bStore.messages(accountID: f.bob, chatID: roomID)
        XCTAssertTrue(shown.isEmpty)
    }

    // A message refused before anything was written is sealed again for the new members. One that may have been written
    // keeps its ciphertext, so it can never arrive twice.
    func testOnlyAMessageThatWasNeverWrittenIsSealedForNewMembers() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let room = RoomFixture(), at = GroupTransport(base: f.aTransport, room: room), carol = "carol@localhost"
        let id = try await queue("For whoever is here", from: f.alice, in: f.aStore)
        func prepare() async throws { try await f.a.prepareGroupMessage(account: f.alice, messageID: id, room: roomID, transport: at) }
        func recipients() async throws -> Set<String> {
            let prepared = try await f.a.outgoingGroupEnvelope(account: f.alice, messageID: id, room: roomID, transport: at)
            return Set(prepared.envelope.keys.compactMap(\.recipientJID))
        }
        try await prepare()
        let before = try await recipients()
        XCTAssertEqual(before, [f.bob])
        let claimed = try await f.aStore.claimNextOutgoing(accountID: f.alice)
        let refused = try XCTUnwrap(claimed)
        try await f.aStore.releaseUnsentSubmission(refused)
        await room.setMembers([f.alice, f.bob, carol])
        _ = try await member(carol, f, room: room)
        try await acceptEveryone(f.a, account: f.alice, transport: at)
        try await prepare()
        let after = try await recipients()
        XCTAssertEqual(after, [f.bob, carol])

        let sent = try await f.aStore.claimNextOutgoing(accountID: f.alice)
        try await f.aStore.finishOutgoingSubmission(try XCTUnwrap(sent))
        try await f.aStore.retryOutgoing(accountID: f.alice, messageID: id)
        // A retry refused in turn is still a retry.
        let retried = try await f.aStore.claimNextOutgoing(accountID: f.alice)
        try await f.aStore.releaseUnsentSubmission(try XCTUnwrap(retried))
        let written = try await f.aStore.encryptedOutgoing(accountID: f.alice, messageID: id)
        await room.setMembers([f.alice, f.bob])
        do { try await prepare(); XCTFail("The members changed after a possible send") }
        catch { XCTAssertEqual(error as? OMEMOError, .recipientSetChanged) }
        let kept = try await f.aStore.encryptedOutgoing(accountID: f.alice, messageID: id)
        XCTAssertEqual(kept, written)
    }
}
