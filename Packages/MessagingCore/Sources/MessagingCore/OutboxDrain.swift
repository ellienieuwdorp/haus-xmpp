import Foundation
import MessageStore
import OMEMO
import XMPPProtocol

/// One outbox pass on one connection: seals what it can, sends messages in queue order, then every update. A chat
/// that needs a fingerprint decision or keys is held with its messages queued exactly as saved. Never changes trust
/// or sends plaintext content.
public struct OutboxDrain: Sendable {
    let account: String
    let client: XMPPClient
    let encryption: OMEMOService
    let store: MessageStore
    let sender: OutboxSender
    // A group message waits for its room to be joined on this connection.
    let joinedGroups: Set<String>
    // Receipts and markers wait for a pass after the archive walk, so they neither contend with its decryption nor go
    // out one pass at a time while it queues them.
    let defersReceipts: Bool

    public init(account: String, client: XMPPClient, encryption: OMEMOService, store: MessageStore, sender: OutboxSender,
                joinedGroups: Set<String>, defersReceipts: Bool = false) {
        self.account = account; self.client = client; self.encryption = encryption; self.store = store
        self.sender = sender; self.joinedGroups = joinedGroups; self.defersReceipts = defersReceipts
    }

    /// `hold` and `groupFailed` return the chats they marked as held for trust.
    public struct Hooks: Sendable {
        public var hold: @MainActor @Sendable (_ blocked: [String: String]) -> Set<String> = { Set($0.keys) }
        public var groupPrepared: @MainActor @Sendable (_ room: String) -> Void = { _ in }
        public var groupFailed: @MainActor @Sendable (_ room: String, _ error: any Error) -> Set<String> = { room, _ in [room] }
        /// Files queued as replies that went without the reply because their chat fell back to legacy OMEMO.
        public var repliesDropped: @MainActor @Sendable (_ messageIDs: Set<String>) -> Void = { _ in }
        /// Messages, reactions and unsends that won't be sent, if any, for their reasons. Without it, what the user has to
        /// hear about stays queued where that is possible.
        public var failed: (@MainActor @Sendable (_ messages: [RejectedOutgoing]) -> Void)?
        public var didChange: @Sendable () async -> Void = {}

        public init(hold: @escaping @MainActor @Sendable (_ blocked: [String: String]) -> Set<String> = { Set($0.keys) },
                    groupPrepared: @escaping @MainActor @Sendable (_ room: String) -> Void = { _ in },
                    groupFailed: @escaping @MainActor @Sendable (_ room: String, _ error: any Error) -> Set<String> = { room, _ in [room] },
                    repliesDropped: @escaping @MainActor @Sendable (_ messageIDs: Set<String>) -> Void = { _ in },
                    failed: (@MainActor @Sendable (_ messages: [RejectedOutgoing]) -> Void)? = nil,
                    didChange: @escaping @Sendable () async -> Void = {}) {
            self.hold = hold; self.groupPrepared = groupPrepared; self.groupFailed = groupFailed
            self.repliesDropped = repliesDropped; self.failed = failed; self.didChange = didChange
        }
    }

    /// Returns the chats held for a fingerprint decision or a group problem.
    public func run(_ hooks: Hooks = Hooks()) async throws -> Set<String> {
        let account = account, client = client, encryption = encryption, joinedGroups = joinedGroups
        let start = Date()
        let preparation = try await encryption.prepareAvailableMessages(account: account, transport: client)
        await hooks.failed?(preparation.failed)
        var heldForTrust = await hooks.hold(preparation.blockedChats)
        if !preparation.droppedReplies.isEmpty { await hooks.repliesDropped(preparation.droppedReplies) }
        let requestAcknowledgement: @Sendable () async -> Void = {
            // A request that cannot be written leaves the stanzas unacknowledged, for a resume or the archive to settle.
            try? await client.requestAcknowledgement()
        }
        try await Self.preparingAgainAfterRefusal(while: { await client.isOnline }) {
            let queued = try await store.queuedOutgoing(accountID: account)
            // One sent and returned in the first try waits for its time.
            var preparedIDs = preparation.messageIDs.intersection(queued.map(\.id))
            for message in queued where joinedGroups.contains(message.chatID) {
                do {
                    try await encryption.prepareGroupMessage(account: account, messageID: message.id, room: message.chatID, transport: client)
                    preparedIDs.insert(message.id)
                    await hooks.groupPrepared(message.chatID)
                } catch {
                    if error is CancellationError { throw error }
                    heldForTrust.formUnion(await hooks.groupFailed(message.chatID, error))
                }
            }
            return preparedIDs
        } send: { preparedIDs in
            try await Self.acknowledging(request: requestAcknowledgement) { messagesWritten in
                try await sender.drain(accountID: account, messageIDs: preparedIDs, send: { message in
                    if joinedGroups.contains(message.chatID) {
                        let prepared: PreparedGroupMessage
                        do {
                            prepared = try await encryption.outgoingGroupEnvelope(account: account, messageID: message.id, room: message.chatID,
                                                                                      transport: client)
                        } catch { throw OutboxSendFailure.notAttempted }
                        await messagesWritten.note()
                        _ = try await client.sendEncryptedGroupMessage(room: message.chatID, envelope: prepared.envelope, id: message.id, expectedMembers: prepared.members)
                    } else {
                        let envelope: XMPPOMEMOEnvelope
                        do { envelope = try await encryption.outgoingEnvelope(account: account, messageID: message.id) }
                        catch { throw OutboxSendFailure.notAttempted }
                        await messagesWritten.note()
                        // Always requested; the receipt settings only gate what we send back.
                        _ = try await client.sendEncryptedMessage(to: message.chatID, envelope: envelope, id: message.id,
                                                                  requestReceipt: true, markable: true)
                    }
                }, didChange: hooks.didChange)
            }
        }
        let expired = try await store.postponeRetries(accountID: account, chatIDs: joinedGroups.union(preparation.blockedChats.keys), dueBy: start)
        await hooks.failed?(expired)
        // Preparation seals; the flush re-validates and sends.
        let updates = try await encryption.prepareAvailableUpdates(account: account, transport: client, deferringReceipts: defersReceipts,
                                                                    withdrawing: hooks.failed != nil)
        await hooks.failed?(updates.failed)
        heldForTrust.formUnion(await hooks.hold(updates.blockedChats))
        let group = try await prepareGroupUpdates(hooks)
        heldForTrust.formUnion(group.held)
        try await Self.acknowledging(request: requestAcknowledgement) { updatesWritten in
            try await flush(updates.messageIDs.union(group.prepared), noting: updatesWritten)
        }
        return heldForTrust
    }

    private func prepareGroupUpdates(_ hooks: Hooks) async throws -> (prepared: Set<String>, held: Set<String>) {
        var queued: [StoredUpdate] = [], prepared: Set<String> = [], held: Set<String> = []
        for kind in [StoredUpdate.Kind.reaction, .retraction, .correction] { queued += try await store.queuedUpdates(accountID: account, kind: kind) }
        for update in queued where joinedGroups.contains(update.chatID) {
            do {
                try await encryption.prepareGroupUpdate(account: account, updateID: update.id, room: update.chatID, transport: client)
                prepared.insert(update.id)
            } catch {
                if error is CancellationError { throw error }
                held.formUnion(await hooks.groupFailed(update.chatID, error))
            }
        }
        return (prepared, held)
    }

    private func flush(_ updateIDs: Set<String>, noting written: WrittenStanzas) async throws {
        let client = client
        try await encryption.flushUpdates(account: account, updateIDs: updateIDs, groupTransport: client) { update, prepared in
            await written.note()
            switch prepared {
            case .encrypted(let to, let envelope):
                // A legacy correction carries its reference outside the ciphertext; the sealed target is the reference.
                let replaces = update.kind == .correction && envelope.profile == .legacy ? update.targetWireID : nil
                _ = try await client.sendEncryptedMessage(to: to, envelope: envelope, id: update.id, replaces: replaces)
            case .group(let room, let envelope, let members):
                _ = try await client.sendEncryptedGroupMessage(room: room, envelope: envelope, id: update.id, expectedMembers: members)
            case .plainReaction(let to, let targetID, let reactions):
                _ = try await client.sendReaction(to: to, targetID: targetID, reactions: reactions, id: update.id)
            case .plainRetraction(let to, let targetID):
                _ = try await client.sendRetraction(to: to, targetID: targetID, id: update.id)
            case .plainReceipt(let to, let targetID, let kind):
                _ = try await client.sendReceipt(to: to, targetID: targetID, kind: kind, id: update.id)
            }
        }
    }

    // A refused message is queued again with nothing written. The members usually just changed, so it is prepared for the
    // new ones and tried once more; nothing else may start another pass. On a lost connection the rest stays queued.
    static func preparingAgainAfterRefusal(while online: () async -> Bool, _ prepare: () async throws -> Set<String>,
                                           send: (Set<String>) async throws -> Void) async throws {
        do { try await send(prepare()) } catch OutboxSendFailure.notAttempted {
            guard await online() else { throw OutboxSendFailure.notAttempted }
            try await send(prepare())
        }
    }

    // One acknowledgement request after a run of writes covers each of them, also when the run ended in an error.
    static func acknowledging(request: () async -> Void, _ run: (WrittenStanzas) async throws -> Void) async throws {
        let written = WrittenStanzas()
        do { try await run(written) } catch {
            if await written.any { await request() }
            throw error
        }
        if await written.any { await request() }
    }
}

actor WrittenStanzas {
    private(set) var any = false
    func note() { any = true }
}
