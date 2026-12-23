import Foundation
import Testing
import XCTest
import MessageStore
import OMEMOCrypto
import XMPPProtocol
@testable import OMEMO

private func peer(_ legacy: DeviceTrust?, _ modern: DeviceTrust?) -> DeviceVersions { DeviceVersions(isPeers: true, legacy: legacy, modern: modern) }
private func own(_ legacy: DeviceTrust?, _ modern: DeviceTrust?) -> DeviceVersions { DeviceVersions(isPeers: false, legacy: legacy, modern: modern) }

private func unwrap<T>(_ value: T?, line: UInt = #line) throws -> T { try XCTUnwrap(value, line: line) }

private let both = peer(.automatic, .automatic)
private let unproven = DeviceVersions(isPeers: true, legacy: .automatic, modern: .automatic, proven: false)

@Test(arguments: [
    // Every trusted device reads OMEMO 2, whatever the chat used before.
    ([both], true, [.modern, .modern, .modern]),
    ([both, own(.accepted, .accepted), peer(.verified, .verified)], true, [.modern, .modern, .modern]),
    ([peer(nil, .automatic)], true, [.modern, .modern, .modern]),
    // A trusted device that reads only legacy OMEMO, theirs or an own one.
    ([peer(.automatic, nil)], true, [.legacy, .legacy, .legacy]),
    ([both, peer(.automatic, nil)], true, [.legacy, .legacy, .legacy]),
    ([both, own(.accepted, nil)], true, [.legacy, .legacy, .legacy]),
    ([both, peer(.verified, .rejected)], true, [.legacy, .legacy, .legacy]),
    // One that publishes OMEMO 2 beside legacy OMEMO without having shown that it reads it, or publishes it alone.
    ([unproven], true, [.legacy, .legacy, .legacy]),
    ([both, unproven], false, [.legacy, .legacy, .modern]),
    ([DeviceVersions(isPeers: true, legacy: nil, modern: .automatic, proven: false)], true, [.modern, .modern, .modern]),
    // One that waits for review or was rejected has no say.
    ([both, peer(.undecided, nil)], true, [.modern, .modern, .modern]),
    ([both, own(.undecided, nil)], true, [.modern, .modern, .modern]),
    ([both, peer(.rejected, nil), own(.rejected, nil)], true, [.modern, .modern, .modern]),
    // A peer whose only trusted device reads legacy OMEMO, beside a rejected one that reads both.
    ([peer(.rejected, .rejected), peer(.accepted, nil)], true, [.legacy, .legacy, .legacy]),
    // Another key in OMEMO 2 than the trusted one.
    ([peer(.verified, .undecided)], true, [.legacy, .legacy, .modern]),
    // A peer without a usable device.
    ([peer(.undecided, nil)], true, [.legacy, .legacy, .modern]),
    ([], true, [.modern, .legacy, .modern]),
    // While an answer is missing a chat stays as it is, and a new one starts where every device can read.
    ([both], false, [.legacy, .legacy, .modern]),
    ([both, peer(.automatic, nil)], false, [.legacy, .legacy, .modern]),
    ([peer(nil, .automatic)], false, [.modern, .legacy, .modern])
] as [([DeviceVersions], Bool, [XMPPOMEMOProfile])])
func aChatsVersionFollowsItsTrustedDevices(devices: [DeviceVersions], settled: Bool, expected: [XMPPOMEMOProfile]) {
    let versions = [nil, .legacy, .modern].map { EncryptionVersionPolicy.version(current: $0, devices: devices, settled: settled) }
    #expect(versions == expected, "for a new chat, one in legacy OMEMO and one in OMEMO 2")
}

extension ServiceFixture {
    // A client of `owner` that publishes, sends and reads legacy OMEMO, and OMEMO 2 only if asked.
    func addLegacyOnlyDevice(of owner: String) async throws -> (service: OMEMOService, store: MessageStore, id: UInt32) {
        try await addDevice(of: owner, readsModern: false)
    }

    func addDevice(of owner: String, readsModern: Bool) async throws -> (service: OMEMOService, store: MessageStore, id: UInt32) {
        let transport = TestTransport(account: owner, server: server)
        let store = try openStore("\(UUID().uuidString).sqlite")
        try await store.acquireTransportOwnership()
        let service = OMEMOService(store: store, protection: protection)
        let modern = await server.devices(owner, .modern)
        try await service.initialize(account: owner, transport: transport)
        if !readsModern { await server.publish(owner, modern, .modern) }
        return (service, store, try await service.localIdentity(account: owner, profile: .legacy).deviceID)
    }

    func remove(_ device: UInt32, of owner: String, _ profile: XMPPOMEMOProfile = .legacy) async {
        await server.publish(owner, await server.devices(owner, profile).filter { $0 != device }, profile)
    }

    // Both sides, set up while neither published OMEMO 2, start publishing it.
    func publishModern() async throws {
        for (owner, service) in [(alice, a), (bob, b)] {
            await server.publish(owner, [try await service.localIdentity(account: owner, profile: .modern).deviceID], .modern)
        }
    }

    func seal(_ message: StoredMessage) async throws -> XMPPOMEMOEnvelope? {
        guard try await a.prepareAvailableMessages(account: alice, transport: aTransport).messageIDs.contains(message.id) else { return nil }
        return try await a.outgoingEnvelope(account: alice, messageID: message.id)
    }
}

@MainActor final class EncryptionVersionTests: XCTestCase {
    private func fixture(_ profile: XMPPOMEMOProfile = .modern) async throws -> ServiceFixture {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(profile)
        return f
    }

    private func overview(_ f: ServiceFixture) async throws -> EncryptionOverview {
        try await f.a.refreshDevices(account: f.alice, peer: f.bob, transport: f.aTransport)
    }

    func testAChatPinnedToLegacyMovesAndKeepsEachDecision() async throws {
        for trust in [DeviceTrust.accepted, .verified, .rejected] {
            let f = try await fixture(.legacy)
            let bob = try unwrap(try await overview(f).devices.first { $0.jid == f.bob })
            try await f.a.setTrust(account: f.alice, deviceID: bob.id, trust: trust)
            try await f.publishModern()
            let moved = try await overview(f)
            // Nobody is left to write to beside a rejected device, so its chat has no reason to move.
            XCTAssertEqual(moved.profile, trust == .rejected ? .legacy : .modern)
            let stored = try await f.a.load(f.alice).1.devices.filter { $0.jid == f.bob }
            XCTAssertEqual(stored.map(\.trust), Array(repeating: trust, count: 2))
            XCTAssertFalse(moved.needsTrust)
            XCTAssertFalse(moved.hasIncompatibleDevices)
            let envelope = try await f.seal(try await f.queue())
            XCTAssertEqual(envelope?.profile, trust == .rejected ? nil : .modern)
        }
    }

    // The device's OMEMO 2 key is not the accepted one, so nothing proves it is the same device.
    func testAnotherKeyInOMEMO2NeitherMovesTheChatNorAsks() async throws {
        let f = try await fixture(.legacy)
        try await f.publishModern()
        let id = try await f.b.localIdentity(account: f.bob, profile: .modern).deviceID
        let bundle = try OMEMOEngine(profile: .modern, deviceID: id).bundle()
        await f.server.publish(f.bob, XMPPOMEMOBundle(profile: .modern, deviceID: id, identityKey: bundle.identityKey,
                                                      signedPreKeyID: bundle.signedPreKeyID,
                                                      signedPreKey: bundle.signedPreKey,
                                                      signedPreKeySignature: bundle.signedPreKeySignature, preKeys: bundle.preKeys))
        let seen = try await overview(f)
        XCTAssertEqual(seen.profile, .legacy)
        XCTAssertFalse(seen.needsTrust || seen.needsIncomingReview)
        let envelope = try await f.seal(try await f.queue())
        XCTAssertEqual(envelope?.profile, .legacy)
    }

    // Theirs or an own one: every device gets every message, the ones still queued included, and what may have been
    // written keeps its exact bytes.
    func testALegacyOnlyDeviceTakesTheChatToLegacyAndBack() async throws {
        for theirs in [true, false] {
            let f = try await fixture()
            let written = try await f.queue("Perhaps written")
            let original = try await f.seal(written)
            let claimed = try await f.aStore.claimNextOutgoing(accountID: f.alice, messageIDs: [written.id])
            _ = try await f.aStore.finishOutgoingSubmission(XCTUnwrap(claimed))
            try await f.aStore.retryOutgoing(accountID: f.alice, messageID: written.id)
            let waiting = try await f.queue("Still queued")
            let first = try await f.seal(waiting)
            XCTAssertEqual(first?.profile, .modern)

            let owner = theirs ? f.bob : f.alice
            let added = try await f.addLegacyOnlyDevice(of: owner)
            let resealed = try unwrap(try await f.seal(waiting))
            XCTAssertEqual(resealed.profile, .legacy)
            XCTAssertTrue(resealed.keys.contains { $0.deviceID == added.id })
            let kept = try await f.a.outgoingEnvelope(account: f.alice, messageID: written.id)
            XCTAssertEqual(kept, original)
            let shown = try await f.a.overview(account: f.alice, peer: f.bob)
            XCTAssertEqual(shown.legacyOnlyDevices.map(\.deviceID), [added.id])
            XCTAssertEqual(shown.legacyOnlyDevices.map(\.jid), [owner])

            let read = try await f.b.receive(account: f.bob, message: f.message(resealed, id: waiting.id), transport: f.bTransport)
            XCTAssertTrue(read)
            try await added.store.createChatIfMissing(accountID: owner, chatID: theirs ? f.alice : f.bob, title: "Chat")
            let copy = XMPPEncryptedMessage(id: waiting.id, from: f.alice + "/phone", to: f.bob, originID: nil, envelope: resealed,
                                            provenance: theirs ? .direct : .sentCarbon)
            let copied = try await added.service.receive(account: owner, message: copy, transport: TestTransport(account: owner, server: f.server))
            XCTAssertTrue(copied)

            await f.remove(added.id, of: owner)
            let after = try await f.seal(try await f.queue("After it left"))
            XCTAssertEqual(after?.profile, .modern)
        }
    }

    // A contact who reads only OMEMO 2 has no other version, so the own device that reads only legacy OMEMO is reported.
    func testAnOwnDeviceThatCannotReadAnOMEMO2OnlyContactIsReported() async throws {
        let f = try await fixture()
        let bob = try await f.b.localIdentity(account: f.bob, profile: .legacy).deviceID
        await f.remove(bob, of: f.bob)
        let own = try await f.addLegacyOnlyDevice(of: f.alice)
        var seen = try await overview(f)
        XCTAssertEqual(seen.profile, .modern)
        XCTAssertEqual(seen.otherVersionOnlyDevices, [f.alice: 1])
        XCTAssertTrue(seen.hasIncompatibleDevices)
        let device = try unwrap(try await f.a.load(f.alice).1.devices.first { $0.deviceID == own.id })
        try await f.a.setTrust(account: f.alice, deviceID: device.id, trust: .rejected)
        seen = try await overview(f)
        XCTAssertFalse(seen.hasIncompatibleDevices)
    }

    // Sending waits for the review of a verified contact's new device, whichever version it reads.
    func testAVerifiedContactsNewLegacyOnlyDeviceNeverDecides() async throws {
        for trust in [DeviceTrust.accepted, .rejected] {
            let f = try await fixture()
            let bob = try unwrap(try await overview(f).devices.first { $0.jid == f.bob })
            try await f.a.setTrust(account: f.alice, deviceID: bob.id, trust: .verified)
            let added = try await f.addLegacyOnlyDevice(of: f.bob)
            let message = try await f.queue()
            let held = try await f.seal(message)
            XCTAssertNil(held)
            let waiting = try await f.a.overview(account: f.alice, peer: f.bob)
            XCTAssertEqual(waiting.profile, .modern)
            XCTAssertTrue(waiting.needsTrust)
            XCTAssertFalse(waiting.needsIncomingReview)
            let device = try XCTUnwrap(waiting.devices.first { $0.deviceID == added.id })
            try await f.a.setTrust(account: f.alice, deviceID: device.id, trust: trust)
            let sent = try unwrap(try await f.seal(message))
            XCTAssertEqual(sent.profile, trust == .accepted ? .legacy : .modern)
            XCTAssertEqual(sent.keys.contains { $0.deviceID == added.id }, trust == .accepted)
        }
    }

    // Made in a legacy chat and still queued when it moves, an update goes along encrypted.
    func testQueuedUpdatesFollowTheChatIntoOMEMO2() async throws {
        let f = try await fixture()
        func stanza(_ envelope: XMPPOMEMOEnvelope, _ id: String) -> XMPPEncryptedMessage {
            XMPPEncryptedMessage(id: id, from: f.alice + "/phone", to: f.bob, originID: nil, envelope: envelope)
        }
        let old = try await f.queue("Sent in legacy OMEMO")
        let added = try await f.addLegacyOnlyDevice(of: f.bob)
        let legacy = try unwrap(try await f.seal(old))
        XCTAssertEqual(legacy.profile, .legacy)
        let claimed = try await f.aStore.claimNextOutgoing(accountID: f.alice, messageIDs: [old.id])
        _ = try await f.aStore.finishOutgoingSubmission(XCTUnwrap(claimed))
        _ = try await f.b.receive(account: f.bob, message: stanza(legacy, old.id), transport: f.bTransport)
        let reaction = try await f.a.queueReactions(account: f.alice, chatID: f.bob, messageID: old.id, reactions: ["👍"])
        func wire() async throws -> XMPPOMEMOProfile? {
            _ = try await f.a.prepareAvailableUpdates(account: f.alice, transport: f.aTransport)
            let wire = try unwrap(try await f.aStore.updateWire(accountID: f.alice, updateID: reaction))
            return f.a.savedEnvelope(wire)?.profile
        }
        var version = try await wire()
        XCTAssertNil(version)

        await f.remove(added.id, of: f.bob)
        _ = try await overview(f)
        version = try await wire()
        XCTAssertEqual(version, .modern)

        // Every kind of update about a message sent in legacy OMEMO reaches it from an OMEMO 2 chat.
        let edit = try await f.a.queueCorrection(account: f.alice, chatID: f.bob, messageID: old.id, body: "Edited in OMEMO 2")
        _ = try await f.a.prepareAvailableUpdates(account: f.alice, transport: f.aTransport)
        for id in [reaction, edit] {
            let envelope = try await f.a.outgoingUpdateEnvelope(account: f.alice, updateID: id)
            XCTAssertEqual(envelope.profile, .modern)
            _ = try await f.b.receive(account: f.bob, message: stanza(envelope, id), transport: f.bTransport)
        }
        let stored = try unwrap(try await f.bStore.messages(accountID: f.bob, chatID: f.alice).first)
        let events = try await f.bStore.events(accountID: f.bob, chatID: f.alice, messageID: stored.id)
        XCTAssertEqual(stored.applying(events).body, "Edited in OMEMO 2")
        XCTAssertEqual(events.compactMap(AuthenticatedReaction.init).map(\.reactions), [["👍"]])
    }

    // Whatever takes the chat to legacy OMEMO, a server that wants to read them included.
    func testWhatWasDoneInOMEMO2IsUndoneRatherThanSentReadable() async throws {
        for sealedBefore in [false, true] {
            let f = try await fixture()
            let own = try await f.queue("Unsend me"), edited = try await f.queue("Edit me")
            for message in [own, edited] {
                _ = try await f.seal(message)
                let claimed = try await f.aStore.claimNextOutgoing(accountID: f.alice, messageIDs: [message.id])
                _ = try await f.aStore.finishOutgoingSubmission(XCTUnwrap(claimed))
            }
            try await f.bStore.createChatIfMissing(accountID: f.bob, chatID: f.alice, title: "Alice")
            _ = try await f.bStore.enqueueOutgoing(StoredMessage(id: "theirs", accountID: f.bob, chatID: f.alice, senderID: f.bob, body: "Hi",
                                                                 isOutgoing: true))
            _ = try await f.b.prepareAvailableMessages(account: f.bob, transport: f.bTransport)
            let sent = try await f.b.outgoingEnvelope(account: f.bob, messageID: "theirs")
            let arriving = XMPPEncryptedMessage(id: "theirs", from: f.bob + "/phone", to: f.alice, originID: nil, envelope: sent, requestsReceipt: true)
            _ = try await f.a.receive(account: f.alice, message: arriving, transport: f.aTransport)
            let theirs = try unwrap(try await f.aStore.messages(accountID: f.alice, chatID: f.bob).first { !$0.isOutgoing })

            let reaction = try await f.a.queueReactions(account: f.alice, chatID: f.bob, messageID: theirs.id, reactions: ["👍"])
            let marker = try unwrap(try await f.a.queueReceipt(account: f.alice, chatID: f.bob, messageID: theirs.id, kind: .marker))
            let unsend = try await f.a.queueRetraction(account: f.alice, chatID: f.bob, messageID: own.id)
            let edit = try await f.a.queueCorrection(account: f.alice, chatID: f.bob, messageID: edited.id, body: "Edited")
            let receipts = try await f.aStore.queuedReceipts(accountID: f.alice).map(\.id)
            XCTAssertEqual(receipts.count, 2)
            if sealedBefore { _ = try await f.a.prepareAvailableUpdates(account: f.alice, transport: f.aTransport) }

            _ = try await f.addLegacyOnlyDevice(of: f.bob)
            let pass = try await f.a.prepareAvailableUpdates(account: f.alice, transport: f.aTransport)
            XCTAssertTrue(pass.messageIDs.contains(edit) && pass.messageIDs.isDisjoint(with: [reaction, unsend] + receipts))
            XCTAssertEqual(pass.failed.map(\.rejection), Array(repeating: MessageStore.olderEncryptionRejection, count: 2))
            XCTAssertEqual(pass.failed.map(\.isWithdrawnReaction), [true, false])
            XCTAssertTrue(pass.failed.allSatisfy(\.showsFailure))
            for id in [reaction, unsend] + receipts {
                let wire = try await f.aStore.updateWire(accountID: f.alice, updateID: id)
                XCTAssertNil(wire)
                let state = try await f.aStore.update(accountID: f.alice, updateID: id)?.transportState
                XCTAssertEqual(state, .failed)
            }
            let reactions = try await f.aStore.reactions(accountID: f.alice, chatID: f.bob, messageID: theirs.id)
            XCTAssertTrue(reactions.isEmpty)
            let returned = try await f.aStore.returnedRevisions(accountID: f.alice, chatID: f.bob)
            XCTAssertEqual(returned, [own.id: ReturnedRevision(body: nil, rejection: MessageStore.olderEncryptionRejection)])
            let again = try await f.a.queueReceipt(account: f.alice, chatID: f.bob, messageID: theirs.id, kind: .marker)
            XCTAssertNil(again, "\(marker) is not sent readable the next time the chat is read")
            let remembered = try await f.a.load(f.alice).1.privateUpdates
            XCTAssertTrue(remembered.isEmpty)

            // Done again in the chat as it is now.
            let retried = try await f.a.queueRetraction(account: f.alice, chatID: f.bob, messageID: own.id)
            let next = try await f.a.prepareAvailableUpdates(account: f.alice, transport: f.aTransport)
            XCTAssertTrue(next.messageIDs.contains(retried))
        }
    }

    // One altered OMEMO 2 list: theirs names only an invented device, or the own one lacks a device.
    func testAHiddenDeviceOfSomeoneVerifiedHoldsTheChatUntilTheUserChooses() async throws {
        for own in [false, true] {
            let f = try await fixture()
            let second = own ? try await f.addDevice(of: f.alice, readsModern: true).id : nil
            let bob = try unwrap(try await overview(f).devices.first { $0.jid == f.bob })
            try await f.a.setTrust(account: f.alice, deviceID: bob.id, trust: .verified)
            let owner = own ? f.alice : f.bob, hidden = second ?? bob.deviceID
            let listed = await f.server.devices(owner, .modern)
            let altered = listed.filter { $0 != hidden } + (own ? [] : [4711])
            await f.server.publish(owner, altered, .modern)

            let message = try await f.queue()
            for _ in 0..<2 {
                let held = try await f.seal(message)
                XCTAssertNil(held)
            }
            var seen = try await f.a.overview(account: f.alice, peer: f.bob)
            XCTAssertEqual(seen.profile, .modern)
            XCTAssertTrue(seen.needsVersionChoice)
            XCTAssertEqual(seen.withheldDevices.map(\.deviceID), [hidden])
            XCTAssertFalse(seen.needsTrust)

            // Only what the user saw is answered, and only for this chat: Carol, verified too, waits for the same own device.
            let carol = "carol@localhost"
            var (revision, state) = try await f.a.load(f.alice)
            state.devices += state.devices.filter { $0.jid == f.bob }.map {
                EncryptionDevice(jid: carol, profile: $0.profile, deviceID: $0.deviceID, identityKey: $0.identityKey, trust: .verified, active: true,
                                 identityChanged: false)
            }
            state.verifiedOwners.insert(carol)
            state.profiles[carol] = .modern
            try await f.a.save(state, revision: revision, account: f.alice)
            do {
                try await f.a.useOlderEncryption(account: f.alice, peer: f.bob, shown: ["another device"])
                XCTFail("Answered for a device the user was not told about")
            } catch { XCTAssertEqual(error as? OMEMOError, .concurrentChange) }
            let unanswered = try await f.seal(message)
            XCTAssertNil(unanswered)
            try await f.a.useOlderEncryption(account: f.alice, peer: f.bob, shown: Set(seen.withheldDevices.map(\.id)))
            let sent = try unwrap(try await f.seal(message))
            XCTAssertEqual(sent.profile, .legacy)
            XCTAssertTrue(sent.keys.contains { $0.deviceID == hidden })
            seen = try await overview(f)
            XCTAssertFalse(seen.needsVersionChoice)
            if own {
                let other = try await f.a.overview(account: f.alice, peer: carol)
                XCTAssertTrue(other.needsVersionChoice)
            }

            // Listed again it brings OMEMO 2 back, and hidden once more it asks once more.
            await f.server.publish(owner, listed, .modern)
            let back = try await f.seal(try await f.queue("Listed again"))
            XCTAssertEqual(back?.profile, .modern)
            await f.server.publish(owner, altered, .modern)
            seen = try await overview(f)
            XCTAssertTrue(seen.needsVersionChoice)
        }
    }

    // Rooms have no legacy form to fall back to.
    func testAGroupWaitsForAMembersLegacyOnlyDevice() async throws {
        let f = try await fixture()
        let room = RoomFixture(), transport = GroupTransport(base: f.aTransport, room: room)
        try await f.aStore.upsertChat(accountID: f.alice, chatID: room.room, title: "Group")
        _ = try await f.aStore.enqueueOutgoing(StoredMessage(id: "group", accountID: f.alice, chatID: room.room, senderID: f.alice, body: "Hi",
                                                             isOutgoing: true))
        let added = try await f.addLegacyOnlyDevice(of: f.bob)
        do {
            try await f.a.prepareGroupMessage(account: f.alice, messageID: "group", room: room.room, transport: transport)
            XCTFail("Sealed past a device that cannot read it")
        } catch { XCTAssertEqual(error as? OMEMOError, .membersWithoutKeys([f.bob])) }
        await f.remove(added.id, of: f.bob)
        try await f.a.prepareGroupMessage(account: f.alice, messageID: "group", room: room.room, transport: transport)
        let sealed = try await f.a.outgoingGroupEnvelope(account: f.alice, messageID: "group", room: room.room, transport: transport)
        XCTAssertEqual(sealed.envelope.profile, .modern)
    }
}
