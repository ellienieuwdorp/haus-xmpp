import Foundation
import Testing
@testable import MessageStore

// A server returns the same message with `wait` errors, at seconds after the first one.
struct SendRetryTests {
    private let start = Date(timeIntervalSince1970: 1_000_000_000)

    private func send(_ store: MessageStore) async throws {
        try await store.finishOutgoingSubmission(#require(await store.claimNextOutgoing(accountID: "self", messageIDs: ["m"])))
    }

    private func bounce(_ store: MessageStore, at seconds: TimeInterval) async throws -> RejectedOutgoing? {
        try await store.rejectOutgoing(accountID: "self", chatID: "peer", wireID: "m", rejection: "remote-server-timeout", temporary: true,
                                       now: start.addingTimeInterval(seconds))
    }

    private func due(_ store: MessageStore, at seconds: TimeInterval) async throws -> Bool {
        try await !store.queuedOutgoing(accountID: "self", dueBy: start.addingTimeInterval(seconds)).isEmpty
    }

    @Test func aTemporaryRefusalSendsTheSameCiphertextAgainUntilTheLimitEvenAcrossARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "retry-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        let first = try MessageStore(url: url)
        try await first.acquireTransportOwnership()
        try await first.upsertChat(accountID: "self", chatID: "peer", title: "Peer")
        try await first.saveEncryptionState(accountID: "self", expectedRevision: nil, data: Data([0]))
        try await first.enqueueOutgoing(StoredMessage(id: "m", accountID: "self", chatID: "peer", senderID: "self", body: "Hi", isOutgoing: true))
        try await first.sealQueuedOutgoing(accountID: "self", messageID: "m", profile: "modern", expectedRevision: 1, state: Data([1]),
                                           wire: Data("sealed".utf8), authenticateWireID: true)
        try await send(first)
        #expect(try await bounce(first, at: 0)?.isRetried == true)
        #expect(try await first.nextRetry(accountID: "self", after: start) == start.addingTimeInterval(15))
        // The same bounce again, from a resumed stream, changes nothing.
        #expect(try await bounce(first, at: 5) == nil)
        #expect(try await !due(first, at: 14))
        #expect(try await due(first, at: 15))
        try await send(first)
        #expect(try await bounce(first, at: 400)?.isRetried == true)
        try await first.close()

        let store = try MessageStore(url: url)
        try await store.acquireTransportOwnership()
        #expect(try await store.message(accountID: "self", messageID: "m")?.transportState == .queued)
        #expect(try await store.encryptedOutgoing(accountID: "self", messageID: "m") == Data("sealed".utf8))
        #expect(try await !due(store, at: 599))
        #expect(try await due(store, at: 600), "the last try, at the limit counted from the first return")
        try await send(store)
        #expect(try await bounce(store, at: 601)?.showsFailure == true)
        let failed = try #require(await store.message(accountID: "self", messageID: "m"))
        #expect(failed.transportState == .failed && failed.rejection == "remote-server-timeout")
        // The user's own retry goes out at once and has its own limit.
        try await store.retryOutgoing(accountID: "self", messageID: "m")
        #expect(try await due(store, at: 602))
        try await send(store)
        #expect(try await bounce(store, at: 603)?.isRetried == true)
        try await store.close()
    }
}
