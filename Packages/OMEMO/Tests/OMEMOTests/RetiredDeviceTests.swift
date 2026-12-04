import XCTest
import MessageStore
import XMPPProtocol
@testable import OMEMO

// What the device ID an account gave up leaves behind: ciphertext still in the outbox.
@MainActor
final class RetiredDeviceTests: XCTestCase {
    // Alice's store only has another wrapping key, and she sets encryption up again.
    private func startOver(_ f: ServiceFixture) async throws -> (service: OMEMOService, deviceID: UInt32) {
        let protection = try StateProtection(key: Data(repeating: 0x55, count: 32))
        let service = OMEMOService(store: f.aStore, protection: protection)
        let lost = try await OMEMOService.unreadableStates(store: f.aStore, protection: protection)
        let started = try await service.startOver(account: f.alice, discarding: lost)
        return (service, try XCTUnwrap(started))
    }

    private func trustEveryone(_ service: OMEMOService, _ account: String, _ peer: String, _ profile: XMPPOMEMOProfile,
                               _ transport: TestTransport) async throws {
        for device in try await service.refreshDevices(account: account, peer: peer, profile: profile, transport: transport).devices where device.active {
            try await service.setTrust(account: account, deviceID: device.id, trust: .accepted)
        }
    }

    func testOnlyCiphertextThatNeverLeftIsSealedAgainByTheNewDevice() async throws {
        for profile in XMPPOMEMOProfile.allCases {
            let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
            try await f.initialize(profile)
            let retried = try await f.queue("Perhaps sent"), unsent = try await f.queue("Never sent")
            try await f.a.prepareQueuedMessages(account: f.alice, transport: f.aTransport)
            let claimed = try await f.aStore.claimNextOutgoing(accountID: f.alice, messageIDs: [retried.id])
            try await f.aStore.finishOutgoingSubmission(try XCTUnwrap(claimed))
            try await f.aStore.retryOutgoing(accountID: f.alice, messageID: retried.id)
            for id in [retried.id, unsent.id] {
                let interrupted = try await f.aStore.claimNextOutgoing(accountID: f.alice, messageIDs: [id])
                try await f.aStore.releaseUnsentSubmission(try XCTUnwrap(interrupted))
            }

            let (service, deviceID) = try await startOver(f)
            try await service.initialize(account: f.alice, transport: f.aTransport)
            try await trustEveryone(service, f.alice, f.bob, profile, f.aTransport)
            let prepared = try await service.prepareAvailableMessages(account: f.alice, transport: f.aTransport)
            XCTAssertEqual(prepared.messageIDs, [unsent.id], "\(profile)")
            let failed = try await f.aStore.message(accountID: f.alice, messageID: retried.id)
            XCTAssertEqual(failed?.transportState, .failed)
            XCTAssertEqual(failed?.rejection, MessageStore.encryptionResetRejection)

            let envelope = try await service.outgoingEnvelope(account: f.alice, messageID: unsent.id)
            XCTAssertEqual(envelope.senderDeviceID, deviceID)
            try await trustEveryone(f.b, f.bob, f.alice, profile, f.bTransport)
            let delivered = try await f.b.receive(account: f.bob, message: f.message(envelope), transport: f.bTransport)
            XCTAssertTrue(delivered)
            let bodies = try await f.bStore.messages(accountID: f.bob, chatID: f.alice).map(\.body)
            XCTAssertEqual(bodies, ["Never sent"])
        }
    }

    func testARoomIsStillARoomBeforeItIsJoinedAgain() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let room = RoomFixture(), transport = GroupTransport(base: f.aTransport, room: room), roomID = room.room
        try await f.aStore.upsertChat(accountID: f.alice, chatID: roomID, title: "Private group")
        try await f.aStore.setGroupNickname(accountID: f.alice, room: roomID, nickname: "alice")
        for id in ["sent", "waiting"] {
            _ = try await f.aStore.enqueueOutgoing(StoredMessage(id: id, accountID: f.alice, chatID: roomID, senderID: f.alice, body: id, isOutgoing: true))
        }
        try await f.a.prepareGroupMessage(account: f.alice, messageID: "sent", room: roomID, transport: transport)
        let prepared = try await f.a.outgoingGroupEnvelope(account: f.alice, messageID: "sent", room: roomID, transport: transport)
        let claimed = try await f.aStore.claimNextOutgoing(accountID: f.alice, messageIDs: ["sent"])
        try await f.aStore.finishOutgoingSubmission(try XCTUnwrap(claimed))

        let (service, _) = try await startOver(f)
        let rooms = try await service.knownGroupRooms(account: f.alice)
        XCTAssertEqual(rooms, [roomID: []], "the next connection joins it again")
        let direct = try await service.prepareAvailableMessages(account: f.alice, transport: f.aTransport)
        XCTAssertTrue(direct.messageIDs.isEmpty && direct.blockedChats.isEmpty)
        try await service.initialize(account: f.alice, transport: f.aTransport)
        for device in try await service.refreshGroupDevices(account: f.alice, room: roomID, transport: transport).devices where device.active {
            try await service.setTrust(account: f.alice, deviceID: device.id, trust: .accepted)
        }
        // Retried while a pass is past its check.
        try await f.aStore.retryOutgoing(accountID: f.alice, messageID: "sent")
        do {
            _ = try await service.outgoingGroupEnvelope(account: f.alice, messageID: "sent", room: roomID, transport: transport)
            XCTFail("Sealed by the old device")
        } catch { XCTAssertEqual(error as? OMEMOError, .recipientSetChanged) }
        _ = try await service.prepareAvailableMessages(account: f.alice, transport: f.aTransport)
        let failed = try await f.aStore.message(accountID: f.alice, messageID: "sent")
        XCTAssertEqual(failed?.transportState, .failed)
        // What the old device sent comes back from the room as our own message.
        let reflected = try XMPPEncryptedGroupMessage(id: "sent", room: roomID, occupant: roomID + "/alice", sender: f.alice, envelope: prepared.envelope,
                                                      provenance: .roomArchive, roomStanzaID: "stanza", hasFallbackBody: true)
        _ = try await service.receiveGroup(account: f.alice, message: reflected, transport: transport)
        let stored = try await f.aStore.messages(accountID: f.alice, chatID: roomID)
        XCTAssertEqual(stored.map(\.body), ["sent", "waiting"])
        XCTAssertEqual(stored.first?.transportState, .serverAccepted)
    }
}
