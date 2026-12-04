import Foundation
import XCTest
import MessageStore
import XMPPProtocol
@testable import OMEMO

private func expectEqual<T: Equatable>(_ a: T, _ b: T, file: StaticString = #filePath, line: UInt = #line) { XCTAssertEqual(a, b, file: file, line: line) }
private func unwrap<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T { try XCTUnwrap(value, file: file, line: line) }

@MainActor final class RetainedEnvelopeTests: XCTestCase {
    // Alice's message waits for Bob's review of her device, then Bob accepts it.
    private func reviewed(_ f: ServiceFixture, rewriting: (Data) throws -> Data = { $0 }) async throws -> StoredMessage {
        try await f.initialize(.legacy, trust: false)
        try await f.aStore.upsertChat(accountID: f.alice, chatID: f.bob, title: f.bob)
        try await f.bStore.upsertChat(accountID: f.bob, chatID: f.alice, title: f.alice)
        for device in try await f.a.overview(account: f.alice, peer: f.bob).devices {
            try await f.a.setTrust(account: f.alice, deviceID: device.id, trust: .accepted)
        }
        let sent = try await f.queue()
        try await f.a.prepareQueuedMessages(account: f.alice, transport: f.aTransport)
        var message = XMPPEncryptedMessage(id: "stanza", from: f.alice + "/phone", to: f.bob, originID: "origin",
                                           envelope: try await f.a.outgoingEnvelope(account: f.alice, messageID: sent.id), requestsReceipt: true)
        message.archiveStanzaID = "archived"
        do { _ = try await f.b.receive(account: f.bob, message: message, transport: f.bTransport); XCTFail("Trust undecided") }
        catch { expectEqual(error as? OMEMOError, .trustRequired) }
        let row = try unwrap(try await f.bStore.pendingEncryptedIncoming(accountID: f.bob).first)
        let replaced = try await f.bStore.replacePendingEncryptedIncomingContext(accountID: f.bob, sender: row.sender, digest: row.digest,
                                                                                 expectedWire: row.wire, wire: rewriting(row.wire))
        XCTAssertTrue(replaced)
        for device in try await f.b.overview(account: f.bob, peer: f.alice).devices {
            try await f.b.setTrust(account: f.bob, deviceID: device.id, trust: .accepted)
        }
        try await f.b.retryPendingIncoming(account: f.bob, transport: f.bTransport)
        return try unwrap(try await f.bStore.messages(accountID: f.bob, chatID: f.alice).first)
    }

    // Receipts, reactions, replies and edits name a legacy message by the ID its sender gave it; XEP-0490 by the
    // archive's.
    func testAReviewedMessageKeepsTheIDsOthersKnowItBy() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        let stored = try await reviewed(f)
        expectEqual(stored.wireID, "origin")
        expectEqual(try await f.bStore.archiveStanzaID(accountID: f.bob, messageID: stored.id), "archived")
        expectEqual(try await f.bStore.queuedReceipts(accountID: f.bob).map(\.targetWireID), ["origin"])
    }

    func testARowKeptWithoutIDsStillDecrypts() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        let stored = try await reviewed(f) { wire in
            var row = try unwrap(try JSONSerialization.jsonObject(with: wire) as? [String: Any])
            for key in ["stanzaID", "originID", "archiveStanzaID", "requestsReceipt"] { XCTAssertNotNil(row.removeValue(forKey: key)) }
            return try JSONSerialization.data(withJSONObject: row)
        }
        expectEqual(stored.body, "Hello encrypted world 👋")
    }
}
