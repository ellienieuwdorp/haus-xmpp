import XCTest
import MessageStore
import XMPPProtocol
@testable import OMEMO

private func expectEqual<T: Equatable>(_ a: T, _ b: T, file: StaticString = #filePath, line: UInt = #line) { XCTAssertEqual(a, b, file: file, line: line) }
private func expectTrue(_ a: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertTrue(a, file: file, line: line) }
private func unwrap<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T { try XCTUnwrap(value, file: file, line: line) }
private func offering(_ preKeyID: UInt32, of bundle: XMPPOMEMOBundle) -> XMPPOMEMOBundle {
    XMPPOMEMOBundle(profile: bundle.profile, deviceID: bundle.deviceID, identityKey: bundle.identityKey, signedPreKeyID: bundle.signedPreKeyID,
                    signedPreKey: bundle.signedPreKey, signedPreKeySignature: bundle.signedPreKeySignature,
                    preKeys: bundle.preKeys.filter { $0.key == preKeyID })
}

extension ServiceTests {
    func testPendingReasonsFollowDeviceKnowledgeAndTrust() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern, trust: false)
        try await f.bStore.createChatIfMissing(accountID: f.bob, chatID: f.alice, title: "Alice")
        for device in try await f.a.overview(account: f.alice, peer: f.bob).devices where device.active {
            try await f.a.setTrust(account: f.alice, deviceID: device.id, trust: .accepted)
        }
        // A prekey opens one session. Both installations of alice seal before bob decrypts either message, so each is
        // offered its own; the same random pick would leave the later message unreadable.
        let bobBundle = try await f.server.bundle(f.bob, f.b.overview(account: f.bob, peer: f.alice).localDeviceID, .modern)
        await f.server.publish(f.bob, offering(1, of: bobBundle))
        let first = try await f.queue("From the known device")
        try await f.a.prepareQueuedMessages(account: f.alice, transport: f.aTransport)
        let known = try await f.a.outgoingEnvelope(account: f.alice, messageID: first.id)
        do { _ = try await f.b.receive(account: f.bob, message: f.message(known), transport: f.bTransport); XCTFail("Trust undecided") }
        catch { expectEqual(error as? OMEMOError, .trustRequired) }
        expectEqual(try await f.bStore.pendingEncryptedIncoming(accountID: f.bob).map(\.reason), [.trustPending])

        // A second installation of alice that bob has never fetched: while offline its row waits for keys.
        await f.server.publish(f.bob, offering(2, of: bobBundle))
        let secondStore = try f.openStore("alice-second.sqlite")
        try await secondStore.acquireTransportOwnership()
        let second = OMEMOService(store: secondStore, protection: f.protection)
        try await second.initialize(account: f.alice, transport: f.aTransport)
        for device in try await second.refreshDevices(account: f.alice, peer: f.bob, profile: .modern, transport: f.aTransport).devices where device.active {
            try await second.setTrust(account: f.alice, deviceID: device.id, trust: .accepted)
        }
        try await secondStore.upsertChat(accountID: f.alice, chatID: f.bob, title: "Bob")
        let other = StoredMessage(id: "from-second", accountID: f.alice, chatID: f.bob, senderID: f.alice, body: "From the new device", isOutgoing: true)
        _ = try await secondStore.enqueueOutgoing(other)
        try await second.prepareQueuedMessages(account: f.alice, transport: f.aTransport)
        let unknown = try await second.outgoingEnvelope(account: f.alice, messageID: other.id)
        do { _ = try await f.b.receive(account: f.bob, message: f.message(unknown, id: "second"), transport: OfflineTransport()); XCTFail("Device unknown") }
        catch { expectEqual(error as? OMEMOError, .unavailable) }
        let pending = try await f.bStore.pendingEncryptedIncoming(accountID: f.bob)
        expectEqual(pending.map(\.reason), [.trustPending, .keysPending])

        // A trust decision retries only trust-pending rows.
        try await f.b.retryPendingIncoming(account: f.bob, transport: OfflineTransport(), reasons: [.trustPending])
        expectEqual(try await f.bStore.pendingEncryptedIncoming(accountID: f.bob).count, 2)
        let author = try unwrap(try await f.b.overview(account: f.bob, peer: f.alice).devices.first { $0.jid == f.alice && $0.active })
        try await f.b.setTrust(account: f.bob, deviceID: author.id, trust: .verified)
        try await f.b.retryPendingIncoming(account: f.bob, transport: OfflineTransport(), reasons: [.trustPending])
        expectEqual(try await f.bStore.messages(accountID: f.bob, chatID: f.alice).map(\.body), [first.body])
        expectEqual(try await f.bStore.pendingEncryptedIncoming(accountID: f.bob).map(\.reason), [.keysPending])

        // The owner's device list arrives: the row is refreshed and now waits for trust instead.
        do {
            try await f.b.retryPendingIncoming(account: f.bob, transport: f.bTransport, reasons: [.keysPending], sender: f.alice)
            XCTFail("New device undecided")
        } catch { expectEqual(error as? OMEMOError, .trustRequired) }
        expectEqual(try await f.bStore.pendingEncryptedIncoming(accountID: f.bob).map(\.reason), [.trustPending])
        for device in try await f.b.overview(account: f.bob, peer: f.alice).devices where device.active && device.trust == .undecided {
            try await f.b.setTrust(account: f.bob, deviceID: device.id, trust: .accepted)
        }
        try await f.b.retryPendingIncoming(account: f.bob, transport: f.bTransport, reasons: [.trustPending])
        expectEqual(try await f.bStore.messages(accountID: f.bob, chatID: f.alice).map(\.body), [first.body, other.body])
        expectTrue(try await f.bStore.pendingEncryptedIncoming(accountID: f.bob).isEmpty)
    }
}
