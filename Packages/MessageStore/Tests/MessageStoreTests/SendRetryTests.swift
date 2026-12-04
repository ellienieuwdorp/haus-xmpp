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

    private func withSentMessage(_ operation: (MessageStore, URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "retry-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        let store = try MessageStore(url: url)
        try await store.acquireTransportOwnership()
        try await store.upsertChat(accountID: "self", chatID: "peer", title: "Peer")
        try await store.saveEncryptionState(accountID: "self", expectedRevision: nil, data: Data([0]))
        try await store.enqueueOutgoing(StoredMessage(id: "m", accountID: "self", chatID: "peer", senderID: "self", body: "Hi", isOutgoing: true))
        try await store.sealQueuedOutgoing(accountID: "self", messageID: "m", profile: "modern", expectedRevision: 1, state: Data([1]),
                                           wire: Data("sealed".utf8), authenticateWireID: true)
        try await send(store)
        try await operation(store, url)
        try await store.close()
    }

    private func unsend(_ store: MessageStore) async throws {
        try await store.enqueueMessageUpdate(accountID: "self", id: "unsend", kind: .retraction, chatID: "peer", targetMessageID: "m", createdAt: start)
    }

    private func held(_ store: MessageStore, at seconds: TimeInterval) async throws -> [RejectedOutgoing] {
        let now = start.addingTimeInterval(seconds)
        return try await store.postponeRetries(accountID: "self", chatIDs: ["peer"], dueBy: now, now: now)
    }

    @Test func aRetryThatCannotBePreparedWaitsAgainAndEndsWithTheReasonItWasReturnedFor() async throws {
        try await withSentMessage { store, _ in
            let returned = try await bounce(store, at: 0)
            #expect(returned?.isRetried == true)
            #expect(try await held(store, at: 14).isEmpty)
            #expect(try await store.nextRetry(accountID: "self", after: start) == start.addingTimeInterval(15))
            #expect(try await held(store, at: 20).isEmpty)
            #expect(try await store.nextRetry(accountID: "self", after: start.addingTimeInterval(20)) == start.addingTimeInterval(40))
            #expect(try await store.nextRetry(accountID: "self", after: start.addingTimeInterval(50)) == start.addingTimeInterval(100), "overdue and untried")
            #expect(try await held(store, at: 600) == [RejectedOutgoing(chatID: "peer", messageID: "m", rejection: "remote-server-timeout")])
            #expect(try await store.message(accountID: "self", messageID: "m")?.transportState == .failed)
        }
    }

    @Test func anUnsentMessageIsNeverSentAgain() async throws {
        try await withSentMessage { store, _ in
            #expect(try await bounce(store, at: 0)?.isRetried == true)
            try await unsend(store)
            #expect(try await !due(store, at: 600))
            #expect(try await store.message(accountID: "self", messageID: "m")?.transportState == .failed)
        }
        try await withSentMessage { store, _ in
            try await unsend(store)
            #expect(try await bounce(store, at: 0)?.isRetried == false)
        }
    }

    @Test func aTemporaryRefusalSendsTheSameCiphertextAgainUntilTheLimitEvenAcrossARelaunch() async throws {
        try await withSentMessage { first, url in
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
}
