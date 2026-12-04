import Foundation
import MessageStore
import XMPPProtocol

/// One in-process sender. The database owns messages and attempt identity. A completed transport write implies
/// neither an SM acknowledgement nor recipient delivery.
public actor OutboxSender {
    private let store: MessageStore
    private var running = false

    public init(store: MessageStore) { self.store = store }

    /// Caller cancels on session replacement. Never automatically replays uncertain attempts.
    public func drain(
        accountID: String,
        messageIDs: Set<String>? = nil,
        send: @Sendable (StoredMessage) async throws -> Void,
        didChange: @Sendable () async -> Void = {}
    ) async throws {
        guard !running else { return }
        running = true
        defer { running = false }
        // A message returned meanwhile waits for its time.
        var remaining = messageIDs
        while !Task.isCancelled {
            guard let attempt = try await store.claimNextOutgoing(accountID: accountID, messageIDs: remaining) else { return }
            remaining?.remove(attempt.message.id)
            await didChange()
            if Task.isCancelled {
                try await store.releaseUnsentSubmission(attempt)
                await didChange()
                return
            }
            do {
                try await send(attempt.message)
            } catch where error is OutboxSendFailure || error is XMPPGroupError || error as? XMPPClientError == .notConnected {
                // Only a refusal before the stanza was journaled or written can safely return this claim to the queue, as
                // that of a client that is not online.
                try await store.releaseUnsentSubmission(attempt)
                await didChange()
                throw OutboxSendFailure.notAttempted
            } catch {
                // The write may have reached the peer even when the completion reports failure.
                try await store.finishOutgoingSubmission(attempt)
                await didChange()
                throw error
            }
            try await store.finishOutgoingSubmission(attempt)
            await didChange()
        }
    }
}

/// A caller may use this only if nothing of the message was journaled or written (for example, a final device-trust
/// check failed). Socket failures must never be translated into this error.
public enum OutboxSendFailure: Error, Sendable { case notAttempted }
