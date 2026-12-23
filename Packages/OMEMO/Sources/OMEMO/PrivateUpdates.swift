import Foundation
import MessageStore
import XMPPProtocol

// Legacy OMEMO has no encrypted form of a reaction, receipt, marker or unsend. One made or sealed while its chat was in
// OMEMO 2 is never sent readable, or a server could read it by changing a device list. Receipts go by their message.
extension AccountEncryptionState {
    static func receiptKey(_ messageID: String) -> String { "receipt " + messageID }

    mutating func notePrivateReceipts(for messages: [StoredMessage]) {
        privateUpdates.formUnion(messages.filter { profiles[$0.chatID] == .modern }.map { Self.receiptKey($0.id) })
    }
}

extension OMEMOService {
    // Queues an update together with its key: an extension ending an outbox pass between two writes would forget the key.
    func queuePrivate<T: Sendable>(_ key: String, chatID: String, account: String,
                                   _ enqueue: @Sendable (isolated MessageStore) throws -> T) async throws -> T {
        let (revision, old) = try await load(account)
        guard old.groupRooms[chatID] == nil, old.profiles[chatID] == .modern else { return try await enqueue(store) }
        var state = old
        state.privateUpdates.insert(key)
        do {
            let queued = try await store.savingEncryptionState(accountID: account, expectedRevision: revision, data: encode(state, account: account), enqueue)
            committed(state, revision: revision, account: account)
            return queued
        } catch { forgetState(account); throw error }
    }

    // A plain update has no recipient devices to look up.
    func version(for update: PendingUpdate, account: String, isPrivate: Bool, transport: any OMEMOTransport,
                 refreshed: inout Set<String>) async throws -> XMPPOMEMOProfile {
        var selected = try await load(account).1.profiles[update.chatID]
        if selected != nil, selected != .legacy || update.plain == nil || isPrivate, !refreshed.contains(update.chatID) {
            try await refreshUnlessCurrent(account: account, peer: update.chatID, transport: transport)
            refreshed.insert(update.chatID)
            selected = try await load(account).1.profiles[update.chatID]
        }
        guard let selected else {
            throw update.kind == .retraction || update.kind == .correction ? OMEMOError.unsupportedMessageUpdate : .unsupportedEncryptedReactions
        }
        return selected
    }

    func isPrivate(_ update: PendingUpdate, account: String) async throws -> Bool {
        guard update.plain != nil else { return false }
        if try await load(account).1.privateUpdates.contains(update.privateKey ?? update.id) { return true }
        return try await store.updateWire(accountID: account, updateID: update.id).flatMap(savedEnvelope) != nil
    }

    func forgetSettledUpdates(account: String) async throws {
        let (revision, old) = try await load(account)
        guard !old.privateUpdates.isEmpty else { return }
        var state = old
        let unsent = try await store.unsentUpdateNames(accountID: account)
        state.privateUpdates.formIntersection(unsent.flatMap { [$0.id, AccountEncryptionState.receiptKey($0.target)] })
        guard state.privateUpdates != old.privateUpdates else { return }
        try await save(state, revision: revision, account: account)
    }
}
