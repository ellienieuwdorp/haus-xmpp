import Foundation
import XCTest
import MessageStore
import XMPPProtocol
@testable import OMEMO

extension ServiceFixture {
    // As if the user had verified a device of `owner` before: new ones wait for a decision.
    func holdNewDevices(of owner: String, in service: OMEMOService, account: String) async throws {
        let (revision, old) = try await service.load(account)
        var state = old
        state.verifiedOwners.insert(owner)
        try await service.save(state, revision: revision, account: account)
    }

    // Alice accepted Bob's devices; Bob still has to decide about hers.
    func initializeWithBobToDecide() async throws {
        try await initialize(.modern, trust: false)
        for device in try await a.overview(account: alice, peer: bob).devices where device.active {
            try await a.setTrust(account: alice, deviceID: device.id, trust: .accepted)
        }
    }
}

@MainActor final class AutomaticTrustTests: XCTestCase {
    private func start(_ f: ServiceFixture, isRequest: Bool = false) async throws {
        for store in [f.aStore, f.bStore] { try await store.acquireTransportOwnership() }
        try await f.a.initialize(account: f.alice, transport: f.aTransport)
        try await f.b.initialize(account: f.bob, transport: f.bTransport)
        if !isRequest { try await f.bStore.upsertChat(accountID: f.bob, chatID: f.alice, title: "Alice") }
        _ = try await f.a.refreshDevices(account: f.alice, peer: f.bob, profile: .modern, transport: f.aTransport)
    }

    private func addSecondBobDevice(_ f: ServiceFixture) async throws -> UInt32 {
        let store = try f.openStore("bob-second.sqlite")
        try await store.acquireTransportOwnership()
        let second = OMEMOService(store: store, protection: f.protection)
        try await second.initialize(account: f.bob, transport: f.bTransport)
        try await f.b.maintainLocalAdvertisement(account: f.bob, profile: .modern, transport: f.bTransport)
        return try await second.localIdentity(account: f.bob, profile: .modern).deviceID
    }

    private func sealedFor(_ f: ServiceFixture, _ id: String) async throws -> Set<UInt32> {
        let prepared = try await f.a.prepareAvailableMessages(account: f.alice, transport: f.aTransport)
        XCTAssertEqual(prepared.blockedChats, [:])
        XCTAssertTrue(prepared.messageIDs.contains(id))
        return Set(try await f.a.outgoingEnvelope(account: f.alice, messageID: id).keys.map(\.deviceID))
    }

    // A message sealed before a device appeared is sealed again for it, unless it may have been written already: then its
    // exact ciphertext goes out and only that device misses it.
    func testASealedMessageReachesADeviceTrustedSinceUnlessItMayHaveBeenSent() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await start(f)
        let written = try await f.queue("May have been sent").id
        let before = try await sealedFor(f, written)
        let claimed = try await f.aStore.claimNextOutgoing(accountID: f.alice)
        try await f.aStore.finishOutgoingSubmission(try XCTUnwrap(claimed))
        try await f.aStore.retryOutgoing(accountID: f.alice, messageID: written)
        let ciphertext = try await f.aStore.encryptedOutgoing(accountID: f.alice, messageID: written)
        let waiting = try await f.queue("Never sent").id
        let waitingBefore = try await sealedFor(f, waiting)
        XCTAssertEqual(waitingBefore, before)

        let second = try await addSecondBobDevice(f)
        let after = try await sealedFor(f, waiting)
        XCTAssertEqual(after, before.union([second]))
        let kept = try await sealedFor(f, written)
        XCTAssertEqual(kept, before)
        let unchanged = try await f.aStore.encryptedOutgoing(accountID: f.alice, messageID: written)
        XCTAssertEqual(unchanged, ciphertext)
    }

    // The store as the release before automatic trust left it: messages wait both ways for a decision nobody made.
    func testAnUpdateReleasesWhatWaitedInOrderAndOnce() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern, trust: false)
        try await f.bStore.upsertChat(accountID: f.bob, chatID: f.alice, title: "Alice")
        for device in try await f.a.overview(account: f.alice, peer: f.bob).devices {
            try await f.a.setTrust(account: f.alice, deviceID: device.id, trust: .accepted)
        }
        for body in ["First", "Second", "Third"] {
            let id = try await f.queue(body).id
            try await f.a.prepareQueuedMessages(account: f.alice, transport: f.aTransport)
            let message = f.message(try await f.a.outgoingEnvelope(account: f.alice, messageID: id), id: id, fallbackBody: true)
            do { _ = try await f.b.receive(account: f.bob, message: message, transport: f.bTransport); XCTFail("Nobody decided") }
            catch { XCTAssertEqual(error as? OMEMOError, .trustRequired) }
        }
        let reply = StoredMessage(id: "reply", accountID: f.bob, chatID: f.alice, senderID: f.bob, body: "Waited too", isOutgoing: true)
        _ = try await f.bStore.enqueueOutgoing(reply)
        let held = try await f.b.prepareAvailableMessages(account: f.bob, transport: f.bTransport)
        XCTAssertTrue(held.messageIDs.isEmpty)
        let (revision, old) = try await f.b.load(f.bob)
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        json["verifiedOwners"] = nil
        try await f.bStore.saveEncryptionState(accountID: f.bob, expectedRevision: revision,
                                               data: f.protection.seal(JSONSerialization.data(withJSONObject: json), account: f.bob))

        let updated = OMEMOService(store: f.bStore, protection: f.protection)
        for _ in 0..<2 { try await updated.retryPendingIncoming(account: f.bob, transport: f.bTransport) }
        let shown = try await f.bStore.messages(accountID: f.bob, chatID: f.alice).filter { !$0.isOutgoing }.map(\.body)
        XCTAssertEqual(shown, ["First", "Second", "Third"])
        let released = try await updated.prepareAvailableMessages(account: f.bob, transport: f.bTransport)
        XCTAssertEqual(released.messageIDs, [reply.id])
        XCTAssertEqual(released.blockedChats, [:])
    }

    // A change that never reached the socket is sealed again for a device trusted since; one that may have been written
    // keeps its exact ciphertext.
    func testAQueuedUpdateReachesADeviceTrustedSince() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await start(f)
        let sent = try await f.queue("Original")
        _ = try await sealedFor(f, sent.id)
        let update = try await f.a.queueCorrection(account: f.alice, chatID: f.bob, messageID: sent.id, body: "Edited")
        func sealed() async throws -> Set<UInt32> {
            let prepared = try await f.a.prepareAvailableUpdates(account: f.alice, transport: f.aTransport)
            XCTAssertTrue(prepared.messageIDs.contains(update))
            return Set(try await f.a.outgoingUpdateEnvelope(account: f.alice, updateID: update).keys.map(\.deviceID))
        }
        let before = try await sealed()
        let second = try await addSecondBobDevice(f)
        let after = try await sealed()
        XCTAssertEqual(after, before.union([second]))
        let claimed = try await f.aStore.claimNextUpdate(accountID: f.alice, updateIDs: [update])
        let claim = try XCTUnwrap(claimed)
        try await f.aStore.finishUpdateSubmission(accountID: f.alice, updateID: update, attemptID: claim.attemptID)
        let prepared = try await f.a.prepareAvailableUpdates(account: f.alice, transport: f.aTransport)
        XCTAssertFalse(prepared.messageIDs.contains(update))
        let wire = try await f.aStore.updateWire(accountID: f.alice, updateID: update)
        XCTAssertEqual(wire, claim.wire)
    }

    // A device accepted in a group or by an earlier release answers nothing for its owner's direct messages.
    func testAStrangersMessageFromAnAcceptedDeviceWaitsForTheRequest() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await start(f, isRequest: true)
        let seen = try await f.b.refreshDevices(account: f.bob, peer: f.alice, profile: .modern, transport: f.bTransport).devices
        for device in seen where device.jid == f.alice {
            try await f.b.setTrust(account: f.bob, deviceID: device.id, trust: .accepted)
        }
        let id = try await f.queue("Accepted before").id
        _ = try await sealedFor(f, id)
        let message = f.message(try await f.a.outgoingEnvelope(account: f.alice, messageID: id), id: id, fallbackBody: true)
        do { _ = try await f.b.receive(account: f.bob, message: message, transport: f.bTransport); XCTFail("Not accepted yet") }
        catch { XCTAssertEqual(error as? OMEMOError, .trustRequired) }
        let unanswered = try await f.bStore.queuedUpdates(accountID: f.bob, kind: .keyTransport)
        XCTAssertTrue(unanswered.isEmpty)
        try await f.bStore.acceptRequests(accountID: f.bob, chatIDs: [f.alice])
        try await f.b.retryPendingIncoming(account: f.bob, transport: f.bTransport)
        let shown = try await f.bStore.messages(accountID: f.bob, chatID: f.alice).map(\.body)
        XCTAssertEqual(shown, ["Accepted before"])
    }

    // The room answers no read once it put the account out, so only the list from before says who wrote.
    func testAHeldGroupMessageOpensAfterTheRoomPutTheAccountOut() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await start(f)
        let group = "private@conference.localhost", room = RoomFixture()
        try await f.holdNewDevices(of: f.alice, in: f.b, account: f.bob)
        let transport = GroupTransport(base: f.bTransport, room: room)
        let waiting = try await f.b.refreshGroupDevices(account: f.bob, room: group, transport: transport).devices.filter { $0.jid == f.alice }
        try await f.aStore.upsertChat(accountID: f.alice, chatID: group, title: "Group")
        let sent = StoredMessage(id: "before", accountID: f.alice, chatID: group, senderID: f.alice, body: "Before the removal", isOutgoing: true)
        _ = try await f.aStore.enqueueOutgoing(sent)
        let at = GroupTransport(base: f.aTransport, room: room)
        try await f.a.prepareGroupMessage(account: f.alice, messageID: sent.id, room: group, transport: at)
        let envelope = try await f.a.outgoingGroupEnvelope(account: f.alice, messageID: sent.id, room: group, transport: at).envelope
        let message = try XMPPEncryptedGroupMessage(id: sent.id, room: group, occupant: group + "/alice", sender: f.alice, envelope: envelope)
        do { _ = try await f.b.receiveGroup(account: f.bob, message: message, transport: transport); XCTFail("Nobody decided") }
        catch { XCTAssertEqual(error as? OMEMOError, .trustRequired) }

        try await f.b.noteRemoval(from: group, account: f.bob)
        for device in waiting { try await f.b.setTrust(account: f.bob, deviceID: device.id, trust: .accepted) }
        let refusing = GroupTransport(base: f.bTransport, room: room, roomUnavailable: true)
        try? await f.b.retryPendingIncoming(account: f.bob, transport: refusing)
        let shown = try await f.bStore.messages(accountID: f.bob, chatID: group).map(\.body)
        XCTAssertEqual(shown, ["Before the removal"])
    }

    // A member's message is how the account learns that the room let it back in.
    func testAGroupMessageAfterARemovalReadsTheMembersAgain() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await start(f)
        let group = "private@conference.localhost", room = RoomFixture()
        let transport = GroupTransport(base: f.bTransport, room: room), at = GroupTransport(base: f.aTransport, room: room)
        _ = try await f.b.refreshGroupDevices(account: f.bob, room: group, transport: transport)
        try await f.b.noteRemoval(from: group, account: f.bob)
        try await f.aStore.upsertChat(accountID: f.alice, chatID: group, title: "Group")
        let sent = StoredMessage(id: "back", accountID: f.alice, chatID: group, senderID: f.alice, body: "Welcome back", isOutgoing: true)
        _ = try await f.aStore.enqueueOutgoing(sent)
        try await f.a.prepareGroupMessage(account: f.alice, messageID: sent.id, room: group, transport: at)
        let envelope = try await f.a.outgoingGroupEnvelope(account: f.alice, messageID: sent.id, room: group, transport: at).envelope
        let message = try XMPPEncryptedGroupMessage(id: sent.id, room: group, occupant: group + "/alice", sender: f.alice, envelope: envelope)
        let opened = try await f.b.receiveGroup(account: f.bob, message: message, transport: transport)
        XCTAssertTrue(opened)
        let removed = try await f.b.load(f.bob).1.removedRooms
        XCTAssertEqual(removed, [])
    }

    // Reading the archive opens a run of messages at once, and a stranger's stay sealed there too.
    func testAStrangersArchivedMessageWaitsForTheRequest() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await start(f, isRequest: true)
        _ = try await f.b.refreshDevices(account: f.bob, peer: f.alice, profile: .modern, transport: f.bTransport)
        let id = try await f.queue("From the archive").id
        _ = try await sealedFor(f, id)
        let message = f.message(try await f.a.outgoingEnvelope(account: f.alice, messageID: id), id: id, fallbackBody: true)
        let engines = try await f.engines(f.bStore, account: f.bob)
        try await f.b.receiveArchived(account: f.bob, messages: [ArchivedEncryptedMessage(message: message, sentAt: nil)], transport: f.bTransport)
        let untouched = try await f.engines(f.bStore, account: f.bob)
        XCTAssertEqual(untouched, engines)
        let held = try await f.bStore.pendingEncryptedIncoming(accountID: f.bob).map(\.reason)
        XCTAssertEqual(held, [.trustPending])
        try await f.bStore.acceptRequests(accountID: f.bob, chatIDs: [f.alice])
        try await f.b.retryPendingIncoming(account: f.bob, transport: f.bTransport)
        let shown = try await f.bStore.messages(accountID: f.bob, chatID: f.alice).map(\.body)
        XCTAssertEqual(shown, ["From the archive"])
    }

    // The empty message that repairs a session is opened for a member of a group both are in, or their group messages
    // would stay unreadable; not for someone met in a group this account has left or was put out of.
    func testAnEmptyMessageIsAnsweredOnlyForAMemberOfAJoinedGroup() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await start(f, isRequest: true)
        let bob = try await f.a.overview(account: f.alice, peer: f.bob).devices.first { $0.jid == f.bob }
        let device = try XCTUnwrap(bob), group = "private@conference.localhost", room = RoomFixture()
        await room.setMembers([f.alice, f.bob])
        try await f.bStore.upsertChat(accountID: f.bob, chatID: group, title: "Group")
        let transport = GroupTransport(base: f.bTransport, room: room)
        _ = try await f.b.refreshGroupDevices(account: f.bob, room: group, transport: transport)
        func opens() async throws -> Bool {
            try await f.a.repairSession(account: f.alice, deviceID: device.id, transport: f.aTransport)
            let queued = try await f.aStore.queuedUpdates(accountID: f.alice, kind: .keyTransport).last
            let wire = try await f.aStore.updateWire(accountID: f.alice, updateID: try XCTUnwrap(queued).id)
            let envelope = try JSONDecoder().decode(XMPPOMEMOEnvelope.self, from: try XCTUnwrap(wire))
            XCTAssertNil(envelope.payload)
            do { _ = try await f.b.receive(account: f.bob, message: f.message(envelope), transport: transport); return true }
            catch OMEMOError.trustRequired { return false }
        }
        try await f.bStore.setRoomBookmark(accountID: f.bob, room: group, false)
        let left = try await opens()
        XCTAssertFalse(left)
        try await f.bStore.setRoomBookmark(accountID: f.bob, room: group, true)
        try await f.b.noteRemoval(from: group, account: f.bob)
        let removed = try await opens()
        XCTAssertFalse(removed)
        let unanswered = try await f.bStore.queuedUpdates(accountID: f.bob, kind: .keyTransport)
        XCTAssertTrue(unanswered.isEmpty)
        _ = try await f.b.refreshGroupDevices(account: f.bob, room: group, transport: transport)
        let joined = try await opens()
        XCTAssertTrue(joined)
        let answered = try await f.bStore.queuedUpdates(accountID: f.bob, kind: .keyTransport)
        XCTAssertEqual(answered.count, 1)
    }

    // A stranger's device is trusted like any other, but opening a message answers it and looking up its keys tells their
    // server: it waits, sealed, unanswered and unasked about, for the request to be accepted.
    func testAStrangersMessageWaitsUnansweredUntilTheRequestIsAccepted() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await start(f, isRequest: true)
        let log = TransportLog(), transport = CountingTransport(base: f.bTransport, log: log)
        let id = try await f.queue("Hello, stranger").id
        try await f.a.prepareQueuedMessages(account: f.alice, transport: f.aTransport)
        let message = f.message(try await f.a.outgoingEnvelope(account: f.alice, messageID: id), id: id, fallbackBody: true)
        let engines = try await f.engines(f.bStore, account: f.bob)
        do { _ = try await f.b.receive(account: f.bob, message: message, transport: transport); XCTFail("Not accepted yet") }
        catch { XCTAssertEqual(error as? OMEMOError, .trustRequired) }
        try await f.b.retryPendingIncoming(account: f.bob, transport: transport)
        let lookups = await log.fetches
        XCTAssertEqual(lookups, [])
        let candidates = try await f.bStore.pendingNotifications(accountID: f.bob).candidates
        XCTAssertEqual(candidates.map(\.content), [.pendingEncrypted])
        XCTAssertEqual(candidates.map(\.isRequest), [true])
        let untouched = try await f.engines(f.bStore, account: f.bob)
        XCTAssertEqual(untouched, engines)
        let unanswered = try await f.bStore.queuedUpdates(accountID: f.bob, kind: .keyTransport)
        XCTAssertTrue(unanswered.isEmpty)

        try await f.bStore.acceptRequests(accountID: f.bob, chatIDs: [f.alice])
        // Their server does not answer at first: the message then waits for keys like any other.
        try? await f.b.retryPendingIncoming(account: f.bob, transport: OfflineTransport(), sender: f.alice)
        let reasons = try await f.bStore.pendingEncryptedIncoming(accountID: f.bob).map(\.reason)
        XCTAssertEqual(reasons, [.keysPending])
        try await f.b.retryPendingIncoming(account: f.bob, transport: transport, reasons: [.keysPending], sender: f.alice)
        let shown = try await f.bStore.messages(accountID: f.bob, chatID: f.alice).map(\.body)
        XCTAssertEqual(shown, ["Hello, stranger"])
        let answered = try await f.bStore.queuedUpdates(accountID: f.bob, kind: .keyTransport)
        XCTAssertEqual(answered.count, 1)
    }
}
