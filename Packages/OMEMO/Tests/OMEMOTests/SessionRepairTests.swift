import Foundation
import XCTest
import MessageStore
import XMPPProtocol
import OMEMOCrypto
@testable import OMEMO

extension OMEMOService {
    fileprivate func setClock(_ clock: @escaping @Sendable () -> Date) { now = clock }

    // Every session of `account` is gone, as after a lost or rolled-back store.
    fileprivate func loseSessions(_ account: String) async throws {
        let (revision, old) = try await load(account)
        var state = old
        for profile in [XMPPOMEMOProfile.legacy, .modern] {
            let local = try engine(state, profile)
            let stranger = try OMEMOEngine(profile: profile.crypto, deviceID: 1).identityKey
            for device in state.devices where device.profile == profile {
                let address = DeviceAddress(jid: device.jid, deviceID: device.deviceID)
                // A session goes with the identity it was made for.
                try local.trustIdentity(stranger, for: address, resetSession: true)
                try local.trustIdentity(device.identityKey, for: address, resetSession: true)
            }
            state.engines[profile.rawValue] = try local.snapshot()
        }
        try await save(state, revision: revision, account: account)
    }

    fileprivate func brokenSessions(_ account: String) async throws -> Int { try await load(account).1.brokenSessions.count }
}

@MainActor final class SessionRepairTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func send(_ f: ServiceFixture, _ body: String) async throws -> XMPPEncryptedMessage {
        let message = try await f.queue(body)
        try await f.a.prepareQueuedMessages(account: f.alice, transport: f.aTransport)
        return f.message(try await f.a.outgoingEnvelope(account: f.alice, messageID: message.id), id: message.id, fallbackBody: true)
    }

    // Everything `service` queued reaches `receivers`, as the server would hand it on.
    private func deliver(_ service: OMEMOService, _ account: String,
                         to receivers: [(service: OMEMOService, account: String, transport: TestTransport)]) async throws -> Int {
        let sent = Sent()
        try await service.flushUpdates(account: account) { update, prepared in
            guard case .encrypted(let recipient, let envelope) = prepared else { return XCTFail("Not a direct envelope") }
            XCTAssertNil(envelope.payload)
            await sent.add(XMPPEncryptedMessage(id: update.id, from: account, to: recipient, originID: nil, envelope: envelope))
        }
        let messages = await sent.messages
        for message in messages {
            for receiver in receivers where message.to == receiver.account {
                _ = try? await receiver.service.receive(account: receiver.account, message: message, transport: receiver.transport)
            }
        }
        return messages.count
    }

    private actor Sent {
        private(set) var messages: [XMPPEncryptedMessage] = []
        func add(_ message: XMPPEncryptedMessage) { messages.append(message) }
    }

    private func established(_ profile: XMPPOMEMOProfile = .modern) async throws -> ServiceFixture {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(profile)
        let first = try await f.b.receive(account: f.bob, message: try await send(f, "First"), transport: f.bTransport)
        XCTAssertTrue(first)
        // Bob's answer ends Alice's prekey messages.
        _ = try await deliver(f.b, f.bob, to: [(f.a, f.alice, f.aTransport)])
        let start = start
        await f.b.setClock { start }
        return f
    }

    private func fails(_ f: ServiceFixture, _ service: OMEMOService? = nil) async {
        do {
            _ = try await (service ?? f.b).receive(account: f.bob, message: try await send(f, UUID().uuidString), transport: f.bTransport)
            XCTFail("Read without a session")
        } catch { XCTAssertEqual(error as? OMEMOError, .undecryptable) }
    }

    private func repair(_ f: ServiceFixture, _ service: OMEMOService? = nil, rooms: Set<String> = [], blocked: XMPPBlocklist = .init(),
                        log: TransportLog = TransportLog()) async throws -> Int {
        try await (service ?? f.b).repairBrokenSessions(account: f.bob, joinedRooms: rooms, blocked: blocked,
                                                        transport: CountingTransport(base: f.bTransport, log: log)) { _ in true }
    }

    func testABrokenSessionIsRepairedOncePerDayAcrossRelaunches() async throws {
        for profile in [XMPPOMEMOProfile.legacy, .modern] {
            let f = try await established(profile)
            let start = start
            let trust = try await f.b.load(f.bob).1.devices
            try await f.b.loseSessions(f.bob)
            await fails(f)
            let queued = try await f.bStore.queuedUpdates(accountID: f.bob, kind: .keyTransport)
            XCTAssertEqual(queued.count, 0, "Receiving only records the request")

            let app = OMEMOService(store: f.bStore, protection: f.protection)
            await app.setClock { start + 60 }
            let repaired = try await repair(f, app)
            XCTAssertEqual(repaired, 1)
            let delivered = try await deliver(app, f.bob, to: [(f.a, f.alice, f.aTransport)])
            XCTAssertEqual(delivered, 1)
            let readable = try await app.receive(account: f.bob, message: try await send(f, "Readable again"), transport: f.bTransport)
            XCTAssertTrue(readable)
            let after = try await app.load(f.bob).1.devices
            XCTAssertEqual(after, trust)

            let relaunched = OMEMOService(store: f.bStore, protection: f.protection)
            await relaunched.setClock { start + 60 + 86_399 }
            try await relaunched.loseSessions(f.bob)
            await fails(f, relaunched)
            let tooSoon = try await repair(f, relaunched)
            XCTAssertEqual(tooSoon, 0)
            await relaunched.setClock { start + 60 + 86_400 }
            await fails(f, relaunched)
            let nextDay = try await repair(f, relaunched)
            XCTAssertEqual(nextDay, 1)
        }
    }

    func testAMessageThatLeftThisDeviceOutAsksForARepairAndOldOnesDoNot() async throws {
        let f = try await established()
        func leftOut() async throws -> XMPPEncryptedMessage {
            let message = try await send(f, UUID().uuidString)
            let envelope = XMPPOMEMOEnvelope(profile: .modern, senderDeviceID: message.envelope.senderDeviceID, keys: [],
                                             iv: nil, payload: message.envelope.payload)
            return f.message(envelope, fallbackBody: true)
        }
        let old = try await leftOut()
        await OMEMOService.$requestsRepairs.withValue(false) {
            _ = try? await f.b.receive(account: f.bob, message: old, transport: f.bTransport)
        }
        // The archive's copy of a message already handled.
        _ = try? await f.b.receive(account: f.bob, message: old, transport: f.bTransport)
        let afterOld = try await f.b.brokenSessions(f.bob)
        XCTAssertEqual(afterOld, 0)
        let delayed = try await send(f, "Delayed")
        _ = try? await f.b.receive(account: f.bob, message: try await leftOut(), transport: f.bTransport)
        // Sent before the one that left this device out.
        let readable = try await f.b.receive(account: f.bob, message: delayed, transport: f.bTransport, sentAt: start - 60)
        XCTAssertTrue(readable)
        let repaired = try await repair(f)
        XCTAssertEqual(repaired, 1)
    }

    // A contact who gets no delivery receipts learns nothing from what it makes this device repair.
    func testAContactThatCannotSeeThisAccountOnlineWaitsUntilTheUserWrites() async throws {
        let f = try await established()
        try await f.b.loseSessions(f.bob)
        await fails(f)
        let log = TransportLog()
        let blocked = try await repair(f, blocked: XMPPBlocklist([f.alice]), log: log)
        try await f.bStore.setAccountPreferences(accountID: f.bob, AccountPreferences(deliveryReceipts: false))
        let unseen = try await repair(f, log: log)
        XCTAssertEqual([blocked, unseen], [0, 0])
        let calls = await log.calls
        XCTAssertEqual(calls, [])
        _ = try await f.bStore.enqueueOutgoing(StoredMessage(id: "reply", accountID: f.bob, chatID: f.alice, senderID: f.bob, body: "Unreadable here",
                                                             sentAt: start + 1, isOutgoing: true))
        let queued = try await repair(f, log: log)
        XCTAssertEqual(queued, 0)
        let submission = try await f.bStore.claimNextOutgoing(accountID: f.bob)
        XCTAssertNotNil(submission)
        let seen = try await repair(f)
        XCTAssertEqual(seen, 1)
    }

    func testARepairNeverTakesAnotherKeyAndAsksForItOnceADay() async throws {
        let f = try await established()
        let devices = try await f.b.load(f.bob).1.devices
        let alice = try XCTUnwrap(devices.first { $0.jid == f.alice && $0.active })
        try await f.b.loseSessions(f.bob)
        let unread = try await send(f, "Empty").envelope
        let empty = XMPPOMEMOEnvelope(profile: .modern, senderDeviceID: unread.senderDeviceID, keys: unread.keys, iv: nil, payload: nil)
        _ = try? await f.b.receive(account: f.bob, message: f.message(empty, fallbackBody: false), transport: f.bTransport)
        let afterEmpty = try await f.b.brokenSessions(f.bob)
        XCTAssertEqual(afterEmpty, 0, "Two repairs would answer each other")
        await fails(f)
        do {
            _ = try await f.b.repairBrokenSessions(account: f.bob, joinedRooms: [], blocked: .init(), transport: OfflineTransport()) { _ in false }
            XCTFail("A lost stream answers nothing")
        } catch { XCTAssertTrue(error is CancellationError) }
        let other = try OMEMOEngine(profile: .modern, deviceID: alice.deviceID).bundle()
        await f.server.publish(f.alice, XMPPOMEMOBundle(profile: .modern, deviceID: other.deviceID, identityKey: other.identityKey,
                                                        signedPreKeyID: other.signedPreKeyID, signedPreKey: other.signedPreKey,
                                                        signedPreKeySignature: other.signedPreKeySignature, preKeys: other.preKeys))
        let log = TransportLog()
        let first = try await repair(f, log: log), second = try await repair(f, log: log)
        XCTAssertEqual([first, second], [0, 0])
        let calls = await log.calls
        XCTAssertEqual(calls, [.devices(f.alice, .modern), .bundle(f.alice, alice.deviceID, .modern)])
        let after = try await f.b.load(f.bob).1.devices
        XCTAssertEqual(after, devices)
    }

    func testAGroupMemberIsRepairedOnlyInAJoinedRoom() async throws {
        let f = try await established()
        let room = RoomFixture(), roomID = "private@conference.localhost"
        let at = GroupTransport(base: f.aTransport, room: room), bt = GroupTransport(base: f.bTransport, room: room)
        _ = try await f.b.refreshGroupDevices(account: f.bob, room: roomID, transport: bt)
        try await f.b.loseSessions(f.bob)
        try await f.aStore.upsertChat(accountID: f.alice, chatID: roomID, title: "Room")
        _ = try await f.aStore.enqueueOutgoing(StoredMessage(id: "group", accountID: f.alice, chatID: roomID, senderID: f.alice,
                                                               body: "Group", isOutgoing: true))
        try await f.a.prepareGroupMessage(account: f.alice, messageID: "group", room: roomID, transport: at)
        let prepared = try await f.a.outgoingGroupEnvelope(account: f.alice, messageID: "group", room: roomID, transport: at)
        let incoming = try XMPPEncryptedGroupMessage(id: "group", room: roomID, occupant: roomID + "/alice", sender: f.alice, envelope: prepared.envelope)
        do { _ = try await f.b.receiveGroup(account: f.bob, message: incoming, transport: bt); XCTFail("Read without a session") }
        catch { XCTAssertEqual(error as? OMEMOError, .undecryptable) }
        try await f.bStore.setAccountPreferences(accountID: f.bob, AccountPreferences(deliveryReceipts: false))
        let away = try await repair(f)
        let joined = try await repair(f, rooms: [roomID])
        XCTAssertEqual([away, joined], [0, 1])
    }

    // Both lost their sessions, so both repair before either hears of the other's repair.
    func testTwoOwnDevicesRepairingAtOnceSettle() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let tabletStore = try f.openStore("tablet.sqlite")
        try await tabletStore.acquireTransportOwnership()
        let tablet = OMEMOService(store: tabletStore, protection: f.protection)
        try await tablet.initialize(account: f.alice, transport: f.aTransport)
        try await tabletStore.createChatIfMissing(accountID: f.alice, chatID: f.bob, title: f.bob)
        for service in [f.a, tablet] {
            let overview = try await service.refreshDevices(account: f.alice, peer: f.bob, profile: .modern, transport: f.aTransport)
            for device in overview.devices where device.active { try await service.setTrust(account: f.alice, deviceID: device.id, trust: .accepted) }
        }
        let devices = [(service: f.a, store: f.aStore), (service: tablet, store: tabletStore)]
        // What one device sends Bob reaches the other as a carbon.
        func copies(_ body: String) async throws -> [Bool] {
            var messages: [XMPPEncryptedMessage] = []
            for (service, store) in devices {
                let message = StoredMessage(id: UUID().uuidString, accountID: f.alice, chatID: f.bob, senderID: f.alice, body: body, isOutgoing: true)
                _ = try await store.enqueueOutgoing(message)
                try await service.prepareQueuedMessages(account: f.alice, transport: f.aTransport)
                messages.append(XMPPEncryptedMessage(id: message.id, from: f.alice + "/one", to: f.bob, originID: nil,
                                                     envelope: try await service.outgoingEnvelope(account: f.alice, messageID: message.id),
                                                     provenance: .sentCarbon, hasFallbackBody: true))
            }
            var read: [Bool] = []
            for (message, (service, _)) in zip(messages, devices.reversed()) {
                read.append((try? await service.receive(account: f.alice, message: message, transport: f.aTransport)) ?? false)
            }
            return read
        }
        func settles() async throws -> Bool {
            for _ in 0..<4 {
                let first = try await deliver(f.a, f.alice, to: [(tablet, f.alice, f.aTransport)])
                if first + (try await deliver(tablet, f.alice, to: [(f.a, f.alice, f.aTransport)])) == 0 { return true }
            }
            return false
        }
        let before = try await copies("Before")
        let quiet = try await settles()
        XCTAssertEqual(before + [quiet], [true, true, true])
        try await f.a.loseSessions(f.alice)
        try await tablet.loseSessions(f.alice)
        // Asked for directly: what a device without a session writes is a prekey message, which the other reads.
        for (service, _) in devices {
            let other = try await service.load(f.alice).1.devices.first { $0.jid == f.alice && $0.active }
            let device = try XCTUnwrap(other)
            await service.requestRepair(account: f.alice, owner: f.alice, deviceID: device.deviceID, profile: .modern)
            let repairs = try await service.repairBrokenSessions(account: f.alice, joinedRooms: [], blocked: .init(), transport: f.aTransport) { _ in true }
            XCTAssertEqual(repairs, 1)
        }
        let settled = try await settles()
        XCTAssertTrue(settled)
        for body in ["One", "Two", "Three"] {
            let read = try await copies(body)
            XCTAssertEqual(read, [true, true])
        }
        let left = try await [f.a.brokenSessions(f.alice), tablet.brokenSessions(f.alice)]
        XCTAssertEqual(left, [0, 0])
    }
}
