import Foundation
import Testing
import XCTest
import MessageStore
import OMEMOCrypto
import XMPPProtocol
@testable import OMEMO

private func unwrap<T>(_ value: T?, line: UInt = #line) throws -> T { try XCTUnwrap(value, line: line) }

extension ServiceFixture {
    fileprivate func overview(_ service: OMEMOService? = nil) async throws -> EncryptionOverview {
        try await (service ?? a).refreshDevices(account: alice, peer: bob, transport: aTransport)
    }

    fileprivate func seal(from sender: String, _ body: String = "Hello") async throws -> XMPPEncryptedMessage {
        let (service, store, transport, peer) = sender == alice ? (a, aStore, aTransport, bob) : (b, bStore, bTransport, alice)
        let id = UUID().uuidString
        _ = try await store.enqueueOutgoing(StoredMessage(id: id, accountID: sender, chatID: peer, senderID: sender, body: body, isOutgoing: true))
        _ = try await service.prepareAvailableMessages(account: sender, transport: transport)
        let envelope = try await service.outgoingEnvelope(account: sender, messageID: id)
        return XMPPEncryptedMessage(id: id, from: sender + "/phone", to: peer, originID: nil, envelope: envelope)
    }
}

@MainActor final class ModernProofTests: XCTestCase {
    // Both publish OMEMO 2 from now on; what Alice sees of Bob's label is up to `label`.
    private func fixture(label: (XMPPOMEMODeviceLabel) throws -> XMPPOMEMODeviceLabel? = { _ in nil }) async throws -> ServiceFixture {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.legacy)
        try await f.publishModern()
        let (id, published) = try unwrap(await f.server.labels?[f.bob]?.first)
        await f.server.label(f.bob, try label(published).map { [id: $0] } ?? [:])
        return f
    }

    func testOnlyALabelSignedByTheDeviceItselfMovesTheChat() async throws {
        let other = try OMEMOEngine(profile: .modern, deviceID: 1)
        let labels: [(String, (XMPPOMEMODeviceLabel) throws -> XMPPOMEMODeviceLabel?, XMPPOMEMOProfile)] = [
            ("signed", { $0 }, .modern), ("stripped", { _ in nil }, .legacy), ("changed text", { .init(text: "Phone", signature: $0.signature) }, .legacy),
            ("another key", { .init(text: $0.text, signature: try other.sign(Data($0.text.utf8))) }, .legacy)
        ]
        for (name, label, expected) in labels {
            let f = try await fixture(label: label)
            let seen = try await f.overview()
            XCTAssertEqual(seen.profile, expected, name)
            XCTAssertFalse(seen.needsTrust || seen.needsVersionChoice || seen.hasIncompatibleDevices, name)
            XCTAssertEqual(seen.unconfirmedDevices.map(\.jid), expected == .legacy ? [f.bob] : [], name)
            let sent = try await f.seal(from: f.alice)
            XCTAssertEqual(sent.envelope.profile, expected, name)
        }
    }

    // Build 19 drops every label when it changes its own list, and a server can do so at any time.
    func testAProvenDeviceStaysProvenWithoutItsLabel() async throws {
        let f = try await fixture { $0 }
        _ = try await f.overview()
        await f.server.stripLabels()
        for service in [f.a, OMEMOService(store: f.aStore, protection: f.protection)] {
            let seen = try await f.overview(service)
            XCTAssertEqual(seen.profile, .modern)
        }
        // Proof is for this key only.
        let added = try await f.addDevice(of: f.bob, readsModern: true)
        let seen = try await f.overview()
        XCTAssertEqual(seen.profile, .legacy)
        XCTAssertEqual(seen.unconfirmedDevices.map(\.deviceID), [added.id])
    }

    // An empty message shows only that a session exists: a bot that refuses our content answers with one too.
    func testContentInOMEMO2IsProofAndAnEmptyMessageIsNot() async throws {
        for archived in [false, true] {
            let f = try await fixture()
            _ = try await f.overview()
            func receive(_ message: XMPPEncryptedMessage) async throws {
                if archived { try await f.a.receiveArchived(account: f.alice, messages: [.init(message: message, sentAt: Date())], transport: f.aTransport) }
                else { _ = try await f.a.receive(account: f.alice, message: message, transport: f.aTransport) }
            }
            let alices = try await f.b.refreshDevices(account: f.bob, peer: f.alice, transport: f.bTransport)
            XCTAssertEqual(alices.profile, .modern)
            try await f.b.repairSession(account: f.bob, deviceID: unwrap(alices.devices.first { $0.jid == f.alice }).id, transport: f.bTransport)
            let control = try unwrap(try await f.bStore.queuedUpdates(accountID: f.bob, kind: .keyTransport).last)
            let empty = try JSONDecoder().decode(XMPPOMEMOEnvelope.self, from: unwrap(try await f.bStore.updateWire(accountID: f.bob, updateID: control.id)))
            XCTAssertEqual(empty.profile, .modern)
            try await receive(XMPPEncryptedMessage(id: control.id, from: f.bob + "/phone", to: f.alice, originID: nil, envelope: empty))
            var sent = try await f.seal(from: f.alice)
            XCTAssertEqual(sent.envelope.profile, .legacy)

            try await receive(try await f.seal(from: f.bob))
            sent = try await f.seal(from: f.alice)
            XCTAssertEqual(sent.envelope.profile, .modern)
        }
    }

    // Build 19 sends to a group only once it approved every device there, so it holds nothing this device writes to it.
    func testGroupContentIsProof() async throws {
        let f = try await fixture()
        _ = try await f.overview()
        let room = RoomFixture(), bobs = GroupTransport(base: f.bTransport, room: room), alices = GroupTransport(base: f.aTransport, room: room)
        _ = try await f.a.refreshGroupDevices(account: f.alice, room: room.room, transport: alices)
        try await f.bStore.upsertChat(accountID: f.bob, chatID: room.room, title: "Group")
        _ = try await f.bStore.enqueueOutgoing(StoredMessage(id: "group", accountID: f.bob, chatID: room.room, senderID: f.bob, body: "Hi", isOutgoing: true))
        try await f.b.prepareGroupMessage(account: f.bob, messageID: "group", room: room.room, transport: bobs)
        let envelope = try await f.b.outgoingGroupEnvelope(account: f.bob, messageID: "group", room: room.room, transport: bobs).envelope
        let message = try XMPPEncryptedGroupMessage(id: "group", room: room.room, occupant: room.room + "/bob", sender: f.bob, envelope: envelope)
        let opened = try await f.a.receiveGroup(account: f.alice, message: message, transport: alices)
        XCTAssertTrue(opened)
        let sent = try await f.seal(from: f.alice)
        XCTAssertEqual(sent.envelope.profile, .modern)
    }

    // The server stripped the label of a verified contact's new device. What was done in OMEMO 2 stays unreadable to it.
    func testAnApprovedDeviceWithoutProofMovesTheChatVisibly() async throws {
        let f = try await fixture { $0 }
        let bob = try unwrap(try await f.overview().devices.first { $0.jid == f.bob })
        try await f.a.setTrust(account: f.alice, deviceID: bob.id, trust: .verified)
        try await f.bStore.createChatIfMissing(accountID: f.bob, chatID: f.alice, title: "Alice")
        _ = try await f.a.receive(account: f.alice, message: try await f.seal(from: f.bob), transport: f.aTransport)
        let theirs = try unwrap(try await f.aStore.messages(accountID: f.alice, chatID: f.bob).first { !$0.isOutgoing })
        let reaction = try await f.a.queueReactions(account: f.alice, chatID: f.bob, messageID: theirs.id, reactions: ["👍"])

        let added = try await f.addDevice(of: f.bob, readsModern: true)
        await f.server.stripLabels()
        var seen = try await f.overview()
        XCTAssertEqual(seen.profile, .modern)
        XCTAssertTrue(seen.needsTrust)
        try await f.a.setTrust(account: f.alice, deviceID: unwrap(seen.devices.first { $0.deviceID == added.id }).id, trust: .accepted)
        let pass = try await f.a.prepareAvailableUpdates(account: f.alice, transport: f.aTransport)
        XCTAssertFalse(pass.messageIDs.contains(reaction))
        XCTAssertEqual(pass.failed.map(\.rejection), [MessageStore.olderEncryptionRejection])
        seen = try await f.a.overview(account: f.alice, peer: f.bob)
        XCTAssertEqual(seen.profile, .legacy)
        XCTAssertEqual(seen.unconfirmedDevices.map(\.deviceID), [added.id])
    }

    // Every device of an account signs the same words, keeps the others' and adds a lost label once per connection.
    func testOwnLabelSaysNothingAndIsRestoredAtSetupOnly() async throws {
        let f = try await fixture { $0 }
        let first = try unwrap(await f.server.labels?[f.alice])
        let added = try await f.addDevice(of: f.alice, readsModern: true)
        let labels = try unwrap(await f.server.labels?[f.alice])
        XCTAssertEqual(labels.count, 2)
        XCTAssertEqual(Set(labels.values.map(\.text)), ["Haus"])
        XCTAssertEqual(labels.filter { $0.key != added.id }, first)

        await f.server.label(f.alice, [:])
        try await f.a.maintainLocalAdvertisement(account: f.alice, profile: .modern, transport: f.aTransport)
        let unchanged = await f.server.labels?[f.alice]
        XCTAssertEqual(unchanged, [:])
        try await f.a.initialize(account: f.alice, transport: f.aTransport)
        let restored = await f.server.labels?[f.alice]
        XCTAssertEqual(restored?.keys.sorted(), first.keys.sorted())
    }
}

private let me = "me@localhost", contact = "contact@localhost", other = "other@localhost"

// A state as build 19 writes it, or with a record of proofs.
private func state(_ profiles: [String: XMPPOMEMOProfile], proven: [String]? = nil, trust: DeviceTrust = .accepted) throws -> AccountEncryptionState {
    var state = AccountEncryptionState(engines: [:])
    state.profiles = profiles
    for (index, owner) in [me, contact, other].enumerated() {
        let key = try OMEMOEngine(profile: .modern, deviceID: UInt32(index + 1)).identityKey
        state.devices.append(EncryptionDevice(jid: owner, profile: .modern, deviceID: UInt32(index + 1), identityKey: key, trust: trust, active: true,
                                              identityChanged: false))
    }
    state.provenDevices = proven.map(Set.init)
    return state
}

@Test func devicesOfChatsAlreadyInOMEMO2AreProvenOnce() throws {
    func reopened(_ state: AccountEncryptionState) throws -> AccountEncryptionState {
        var read = try JSONDecoder().decode(AccountEncryptionState.self, from: JSONEncoder().encode(state))
        read.seedProvenDevices(account: me)
        return read
    }
    func owners(_ state: AccountEncryptionState) -> [String] { state.devices.filter(state.isProven).map(\.jid) }
    var seeded = try reopened(state([contact: .modern, other: .legacy]))
    #expect(owners(seeded) == [me, contact])
    #expect(owners(try reopened(state([contact: .legacy]))) == [])
    #expect(owners(try reopened(state([contact: .modern], trust: .rejected))) == [])

    // One hidden at that moment was in use too.
    var hidden = try state([contact: .modern])
    for index in hidden.devices.indices { hidden.devices[index].active = false }
    #expect(owners(try reopened(hidden)) == [me, contact])

    // An empty record is one: what the chats do later proves nothing.
    var empty = try reopened(state([contact: .legacy]))
    empty.profiles[contact] = .modern
    #expect(owners(try reopened(empty)) == [])
    seeded.profiles[other] = .modern
    #expect(owners(try reopened(seeded)) == [me, contact])

    // Build 19 drops the record with its next save. Back in a newer build the chats still in OMEMO 2 count again.
    seeded.provenDevices = nil
    #expect(owners(try reopened(seeded)) == [me, contact, other])
}
