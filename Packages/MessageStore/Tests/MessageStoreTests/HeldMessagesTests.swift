import Foundation
import Testing
@testable import MessageStore

private let account = "me@example.org"

// The stored metadata is what `EncryptionRecovery` writes: a direct message at the top level, a room's under `message`.
@Test func heldMessagesCountByConversationWithoutReactionsAndReceipts() async throws {
    try await withEncryptedStore(account: account) { store, _ in
        func hold(_ digest: String, from sender: String, _ wire: String) async throws {
            try await store.retainEncryptedIncoming(accountID: account, sender: sender, digest: digest, wire: Data(wire.utf8))
        }
        try await hold("1", from: "peer@example.org", #"{"sentAt":100,"expectsBubble":true}"#)
        try await hold("2", from: "peer@example.org", #"{"sentAt":50}"#)
        try await hold("3", from: "peer@example.org", #"{"sentAt":900,"expectsBubble":false}"#)
        try await hold("4", from: account, #"{"sentAt":70,"to":"friend@example.org/phone"}"#)
        try await hold("5", from: "peer@example.org", #"{"message":{"room":"room@muc.example.org","hasFallbackBody":true},"sentAt":30}"#)
        try await hold("6", from: "odd@example.org", "not json")
        func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }
        #expect(try await store.heldMessages(accountID: account) == [
            "peer@example.org": HeldMessages(count: 2, newestAt: at(100)), "friend@example.org": HeldMessages(count: 1, newestAt: at(70)),
            "room@muc.example.org": HeldMessages(count: 1, newestAt: at(30)),
        ])
        #expect(try await store.heldMessages(accountID: "other@example.org").isEmpty)
    }
}
