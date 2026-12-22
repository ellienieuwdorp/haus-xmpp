import Foundation
import Testing
import XCTest
import MessageStore
import OMEMOCrypto
import XMPPProtocol
@testable import OMEMO

private let alice = "alice@localhost"

// One identity as both OMEMO versions publish it under one device ID.
private struct Identity {
    let bundles: [XMPPOMEMOProfile: XMPPOMEMOBundle]

    init(deviceID: UInt32) throws {
        let legacy = try OMEMOEngine(profile: .legacy, deviceID: deviceID, preKeyCount: 1)
        let modern = try OMEMOEngine(profile: .modern, sharingIdentityWith: legacy, preKeyCount: 1)
        bundles = try [.legacy: Self.wire(legacy.bundle(), .legacy), .modern: Self.wire(modern.bundle(), .modern)]
    }

    private static func wire(_ bundle: DeviceBundle, _ profile: XMPPOMEMOProfile) -> XMPPOMEMOBundle {
        XMPPOMEMOBundle(profile: profile, deviceID: bundle.deviceID, identityKey: bundle.identityKey, signedPreKeyID: bundle.signedPreKeyID,
                        signedPreKey: bundle.signedPreKey, signedPreKeySignature: bundle.signedPreKeySignature, preKeys: bundle.preKeys)
    }
}

extension AccountEncryptionState {
    @discardableResult
    fileprivate mutating func see(_ identity: Identity, _ profile: XMPPOMEMOProfile) throws -> EncryptionDevice {
        let bundle = try #require(identity.bundles[profile])
        observe(bundle, owner: alice, profile: profile, id: bundle.deviceID, at: Date(timeIntervalSince1970: 0))
        return try #require(devices.last)
    }

    // Written and read again, as another process or the next launch does.
    fileprivate func reopened() throws -> AccountEncryptionState {
        try JSONDecoder().decode(AccountEncryptionState.self, from: JSONEncoder().encode(self))
    }
}

extension ServiceFixture {
    // As if the user had verified a device of `owner` before: new ones wait for a decision.
    func holdNewDevices(of owner: String, in service: OMEMOService, account: String) async throws {
        let (revision, old) = try await service.load(account)
        var state = old
        state.verifiedOwners.insert(owner)
        try await service.save(state, revision: revision, account: account)
    }
}

@Test func aNewDeviceIsTrustedAutomaticallyUntilItsOwnerHasAVerifiedOne() throws {
    var state = AccountEncryptionState(engines: [:])
    let first = try state.see(Identity(deviceID: 1), .legacy)
    #expect(first.trust == .automatic && !first.identityChanged)
    // Accepting is not verifying.
    state.decide(.accepted, about: first)
    #expect(try state.see(Identity(deviceID: 2), .legacy).trust == .automatic)

    state.decide(.verified, about: first)
    #expect(state.devices.first { $0.deviceID == 2 }?.trust == .automatic, "A device trusted before stays trusted")
    let third = try Identity(deviceID: 3)
    #expect(try state.see(third, .legacy).trust == .undecided)
    #expect(try state.see(third, .modern).trust == .undecided, "Verified in the other version counts")
    // The server replaces the verified key and puts it back: neither lets another device in.
    #expect(try state.see(Identity(deviceID: 1), .legacy).trust == .undecided)
    state = try state.reopened()
    #expect(state.devices.first { $0.deviceID == 3 }?.trust == .undecided)
    #expect(try state.see(Identity(deviceID: 4), .legacy).trust == .undecided)
}

@Test func onlyAcceptingWithoutVerifyingLetsNewDevicesInAgain() throws {
    var state = AccountEncryptionState(engines: [:])
    let earlier = try state.see(Identity(deviceID: 1), .modern), verified = try state.see(Identity(deviceID: 2), .modern)
    state.decide(.verified, about: verified)
    state.decide(.rejected, about: verified)
    state = try state.reopened()
    let second = try state.see(Identity(deviceID: 3), .modern), third = try state.see(Identity(deviceID: 4), .modern)
    #expect(second.trust == .undecided && third.trust == .undecided)
    // Neither confirming a device trusted before nor accepting one of two answers for the other.
    state.decide(.accepted, about: third)
    state.decide(.rejected, about: second)
    state.decide(.accepted, about: earlier)
    #expect(try state.see(Identity(deviceID: 5), .modern).trust == .undecided)
    state.decide(.accepted, about: try #require(state.devices.last))
    #expect(try state.see(Identity(deviceID: 6), .modern).trust == .automatic)
}

@Test(arguments: [DeviceTrust.accepted, .verified, .rejected])
func aDecisionHoldsForTheSameKeyInTheOtherVersion(_ trust: DeviceTrust) throws {
    var state = AccountEncryptionState(engines: [:])
    let known = try Identity(deviceID: 1), later = try Identity(deviceID: 2)
    let device = try state.see(known, .legacy)
    try state.see(known, .modern)
    state.decide(trust, about: device)
    #expect(state.devices.map(\.trust) == [trust, trust])
    // Also when that version publishes the key only afterwards.
    state.decide(trust, about: try state.see(later, .legacy))
    #expect(try state.see(later, .modern).trust == trust)
}

@Test func aChangedKeyWaitsInWhicheverVersionItShows() throws {
    var state = AccountEncryptionState(engines: [:])
    let original = try Identity(deviceID: 1), replacement = try Identity(deviceID: 1)
    state.decide(.verified, about: try state.see(original, .legacy))
    let changed = try state.see(replacement, .modern)
    #expect(changed.trust == .undecided && changed.identityChanged)
    #expect(try state.reopened().devices.last?.trust == .undecided)
    // One decision about the new key answers for the version that changes later, whose session starts anew.
    state.decide(.accepted, about: try state.see(replacement, .legacy))
    try state.see(original, .modern)
    let returned = try #require(state.devices.last)
    #expect(returned.trust == .undecided && returned.identityChanged, "A key that returns is a changed key")
    let followed = try state.see(replacement, .modern)
    #expect(followed.trust == .accepted && followed.identityChanged)
    #expect(state.devices.filter { $0.profile == .modern && $0.active }.map(\.id) == [followed.id])
}

@Test func aRejectedDeviceStaysRejectedWheneverItReturns() throws {
    var state = AccountEncryptionState(engines: [:])
    let rejected = try Identity(deviceID: 1)
    state.decide(.rejected, about: try state.see(rejected, .legacy))
    #expect(try state.see(Identity(deviceID: 1), .legacy).trust == .undecided)
    #expect(try state.see(rejected, .legacy).trust == .rejected)
    #expect(try state.see(rejected, .modern).trust == .rejected)
    #expect(try state.reopened().devices.filter { $0.trust == .rejected }.count == 2)
}

// The same key under another device ID, as its owner could publish it again.
@Test func aRejectedKeyStaysRejectedUnderAnyDeviceID() throws {
    var state = AccountEncryptionState(engines: [:])
    let key = try #require(try Identity(deviceID: 1).bundles[.modern])
    func see(under id: UInt32, of owner: String = alice) throws -> EncryptionDevice {
        state.observe(key, owner: owner, profile: .modern, id: id, at: Date(timeIntervalSince1970: 0))
        return try #require(state.devices.last)
    }
    let first = try see(under: 1)
    #expect(try see(under: 2).trust == .automatic)
    state.decide(.rejected, about: first)
    #expect(state.devices.map(\.trust) == [.rejected, .rejected])
    #expect(try see(under: 3).trust == .rejected)
    #expect(try see(under: 3, of: "carol@localhost").trust == .automatic)
}

@Test func twoSpellingsOfAnAddressKeepTheStricterDecision() throws {
    for (kept, respelled, expected) in [(DeviceTrust.accepted, DeviceTrust.rejected, DeviceTrust.rejected), (.rejected, .verified, .rejected),
                                        (.verified, .accepted, .accepted)] {
        var state = AccountEncryptionState(engines: [:])
        let device = try state.see(Identity(deviceID: 1), .modern)
        state.devices = [(alice, kept), ("Alice@localhost", respelled)].map { jid, trust in
            EncryptionDevice(jid: jid, profile: .modern, deviceID: 1, identityKey: device.identityKey, trust: trust, active: true, identityChanged: false)
        }
        for _ in 0..<2 {
            let read = try state.reopened()
            #expect(read.devices.map(\.trust) == [expected] && read.devices.map(\.jid) == [alice])
            state.devices.reverse()
        }
    }
}

// What the release before automatic trust reads of a device record.
private struct EarlierDevice: Decodable {
    enum Trust: String, Decodable { case undecided, accepted, verified, rejected }
    let trust: Trust
}
private struct EarlierState: Decodable { let devices: [EarlierDevice] }

@Test func anEarlierReleaseReadsAutomaticTrustAsUndecidedAndItsStateReadsBack() throws {
    var state = AccountEncryptionState(engines: [:])
    let trusted = try Identity(deviceID: 1), replaced = try Identity(deviceID: 2)
    try state.see(trusted, .legacy)
    try state.see(replaced, .legacy)
    try state.see(Identity(deviceID: 2), .legacy)
    let written = try JSONEncoder().encode(state)
    try state.see(Identity(deviceID: 3), .legacy)
    try state.see(Identity(deviceID: 3), .modern)
    let mixed = try JSONEncoder().encode(state)
    #expect(try JSONDecoder().decode(EarlierState.self, from: written).devices.map(\.trust) == [.undecided, .undecided, .undecided])
    #expect(try JSONDecoder().decode(AccountEncryptionState.self, from: written).devices.map(\.trust) == [.automatic, .automatic, .undecided])

    // As that release writes it: nobody answered yet, one device changed its key, and one has a key of its own in each
    // version, which that release did not notice.
    var json = try #require(try JSONSerialization.jsonObject(with: mixed) as? [String: Any])
    json["verifiedOwners"] = nil
    json["devices"] = try #require(json["devices"] as? [[String: Any]]).map { device in
        device.filter { !["automatic", "addedAt"].contains($0.key) }.merging(device["deviceID"] as? Int == 3 ? ["identityChanged": false] : [:]) { $1 }
    }
    let earlier = try JSONDecoder().decode(AccountEncryptionState.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(earlier.devices.map(\.trust) == [.automatic, .undecided, .undecided, .undecided, .undecided])
    #expect(earlier.devices.map(\.identityChanged) == [false, false, true, true, true])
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
