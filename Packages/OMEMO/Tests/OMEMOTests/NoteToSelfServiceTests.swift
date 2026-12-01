import Foundation
import XCTest
import MessageStore
import XMPPProtocol
@testable import OMEMO

// The account's own chat: sealed only for the account's other devices, kept on this device when there are none.
@MainActor
final class NoteToSelfServiceTests: XCTestCase {
    private func queueNote(_ f: ServiceFixture, store: MessageStore? = nil, body: String = "Buy milk") async throws -> String {
        let store = store ?? f.aStore
        try await store.upsertChat(accountID: f.alice, chatID: f.alice, title: f.alice)
        let note = StoredMessage(id: UUID().uuidString, accountID: f.alice, chatID: f.alice, senderID: f.alice, body: body, isOutgoing: true)
        _ = try await store.enqueueOutgoing(note)
        return note.id
    }

    private func addSecondDevice(_ f: ServiceFixture) async throws -> (service: OMEMOService, store: MessageStore, deviceID: UInt32) {
        let store = try f.openStore("alice-second.sqlite")
        try await store.acquireTransportOwnership()
        let second = OMEMOService(store: store, protection: f.protection)
        try await second.initialize(account: f.alice, transport: f.aTransport)
        for profile in [XMPPOMEMOProfile.legacy, .modern] {
            try await f.a.maintainLocalAdvertisement(account: f.alice, profile: profile, transport: f.aTransport)
        }
        return (second, store, try await second.localIdentity(account: f.alice, profile: .modern).deviceID)
    }

    // With no other own device there is no recipient: the note leaves the outbox unsealed, nothing can claim or send it,
    // and the chat is not held.
    func testNoteWithoutAnotherOwnDeviceStaysOnThisDevice() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let note = try await queueNote(f)

        let prepared = try await f.a.prepareAvailableMessages(account: f.alice, transport: f.aTransport)
        XCTAssertEqual(prepared.keptOnThisDevice, [note])
        XCTAssertTrue(prepared.messageIDs.isEmpty)
        XCTAssertTrue(prepared.blockedChats.isEmpty)

        let stored = try await f.aStore.message(accountID: f.alice, messageID: note)
        let kept = try XCTUnwrap(stored)
        XCTAssertTrue(kept.isKeptOnThisDevice)
        XCTAssertTrue(kept.isOutgoing)
        XCTAssertNil(kept.transportState)
        XCTAssertNil(kept.wireID)
        let queued = try await f.aStore.queuedOutgoing(accountID: f.alice)
        XCTAssertTrue(queued.isEmpty)
        let claimed = try await f.aStore.claimNextOutgoing(accountID: f.alice)
        XCTAssertNil(claimed)
        let encrypted = try await f.aStore.encryptedOutgoing(accountID: f.alice, messageID: note)
        XCTAssertNil(encrypted)
        do {
            _ = try await f.a.outgoingEnvelope(account: f.alice, messageID: note)
            XCTFail("A kept note has no envelope")
        } catch { XCTAssertEqual(error as? OMEMOError, .unavailable) }

        // A later pass finds nothing to do; a message to a peer is never kept.
        try await f.aStore.upsertChat(accountID: f.alice, chatID: f.bob, title: f.bob)
        let toBob = StoredMessage(id: UUID().uuidString, accountID: f.alice, chatID: f.bob, senderID: f.alice, body: "Hi", isOutgoing: true)
        _ = try await f.aStore.enqueueOutgoing(toBob)
        let again = try await f.a.prepareAvailableMessages(account: f.alice, transport: f.aTransport)
        XCTAssertTrue(again.keptOnThisDevice.isEmpty)
        XCTAssertEqual(again.messageIDs, [toBob.id])
        do {
            try await f.aStore.keepQueuedNoteOnThisDevice(accountID: f.alice, messageID: toBob.id)
            XCTFail("Only the account's own chat keeps notes")
        } catch { XCTAssertEqual(error as? MessageStoreError, .invalidTransition) }
    }

    // An unreviewed own device goes to review first; nothing is kept or sealed meanwhile.
    func testUndecidedOwnDeviceHoldsTheNoteForReview() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        _ = try await addSecondDevice(f)
        _ = try await f.a.refreshOwnDevices(account: f.alice, transport: f.aTransport)
        let note = try await queueNote(f)

        let prepared = try await f.a.prepareAvailableMessages(account: f.alice, transport: f.aTransport)
        XCTAssertTrue(prepared.keptOnThisDevice.isEmpty)
        XCTAssertTrue(prepared.messageIDs.isEmpty)
        XCTAssertEqual(Array(prepared.blockedChats.keys), [f.alice])
        XCTAssertEqual(prepared.blockedChats[f.alice], OMEMOError.trustRequired.errorDescription)
        let held = try await f.aStore.message(accountID: f.alice, messageID: note)
        XCTAssertEqual(held?.transportState, .queued)
        XCTAssertFalse(held?.isKeptOnThisDevice ?? true)
    }

    // A trusted other own device gets the only key; there it is our own outgoing message in the same chat, and it asks
    // for no receipt.
    func testNoteIsSealedForOtherOwnDevicesAndArrivesOutgoingWithoutAReceipt() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let second = try await addSecondDevice(f)
        let devices = try await f.a.refreshOwnDevices(account: f.alice, transport: f.aTransport)
        try await f.a.setTrust(account: f.alice, deviceIDs: devices.map(\.id), trust: .accepted)
        let theirs = try await second.service.refreshOwnDevices(account: f.alice, transport: f.aTransport)
        try await second.service.setTrust(account: f.alice, deviceIDs: theirs.map(\.id), trust: .accepted)
        let local = try await f.a.localIdentity(account: f.alice, profile: .modern).deviceID
        let note = try await queueNote(f)

        let prepared = try await f.a.prepareAvailableMessages(account: f.alice, transport: f.aTransport)
        XCTAssertEqual(prepared.messageIDs, [note])
        XCTAssertTrue(prepared.keptOnThisDevice.isEmpty)
        let envelope = try await f.a.outgoingEnvelope(account: f.alice, messageID: note)
        XCTAssertEqual(envelope.keys.map(\.deviceID), [second.deviceID])
        XCTAssertTrue(envelope.keys.allSatisfy { $0.recipientJID == nil || $0.recipientJID == f.alice })
        XCTAssertFalse(envelope.keys.contains { $0.deviceID == local })

        var copy = XMPPEncryptedMessage(id: note, from: f.alice + "/phone", to: f.alice, originID: note, envelope: envelope)
        copy.requestsReceipt = true
        copy.markable = true
        let received = try await second.service.receive(account: f.alice, message: copy, transport: f.aTransport)
        XCTAssertTrue(received)
        let arrived = try await second.store.messages(accountID: f.alice, chatID: f.alice)
        XCTAssertEqual(arrived.map(\.body), ["Buy milk"])
        XCTAssertEqual(arrived.map(\.isOutgoing), [true])
        let receipts = try await second.store.queuedReceipts(accountID: f.alice)
        XCTAssertTrue(receipts.isEmpty)
        let marker = try await second.service.queueReceipt(account: f.alice, chatID: f.alice, messageID: try XCTUnwrap(arrived.first).id, kind: .marker)
        XCTAssertNil(marker)
        // The sending device skips its own echo.
        let echoed = try await f.a.receive(account: f.alice, message: copy, transport: f.aTransport)
        XCTAssertFalse(echoed)
    }
}
