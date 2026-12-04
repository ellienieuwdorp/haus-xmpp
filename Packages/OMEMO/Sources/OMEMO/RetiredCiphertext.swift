import Foundation
import MessageStore
import XMPPProtocol

extension OMEMOService {
    func queuedDirectMessages(account: String) async throws -> [StoredMessage] {
        let rooms = try await knownGroupRooms(account: account)
        var direct: [StoredMessage] = []
        for message in try await store.queuedOutgoing(accountID: account) {
            if try await letGoOfRetiredCiphertext(message), rooms[message.chatID] == nil { direct.append(message) }
        }
        return direct
    }

    // False when ciphertext of a device ID given up since may have arrived: the message fails.
    private func letGoOfRetiredCiphertext(_ message: StoredMessage) async throws -> Bool {
        let account = message.accountID
        guard let wire = try await store.encryptedOutgoing(accountID: account, messageID: message.id), let saved = savedEnvelope(wire),
              saved.senderDeviceID != (try localDeviceID(try await load(account).1, saved.profile)) else { return true }
        // A file's key material went with the old keys.
        if message.attachment == nil, try await store.discardUnsentCiphertext(accountID: account, messageID: message.id) { return true }
        try await store.failQueuedOutgoing(accountID: account, messageID: message.id, rejection: MessageStore.encryptionResetRejection)
        return false
    }

    // Nil when this device is still to seal it. A queued update was never written.
    func sealedUpdate(account: String, updateID: String) async throws -> PreparedEnvelope? {
        guard let wire = try await store.updateWire(accountID: account, updateID: updateID) else { return nil }
        let state = try await load(account).1
        if let saved = try? JSONDecoder().decode(PreparedEnvelope.self, from: wire),
           saved.envelope.senderDeviceID == (try localDeviceID(state, saved.envelope.profile)) { return saved }
        guard try await store.discardUnsentUpdateWire(accountID: account, updateID: updateID) else { throw OMEMOError.recipientSetChanged }
        return nil
    }

    // An edited caption is sent with its file.
    func requireFileKeys(of message: StoredMessage) throws {
        guard let file = message.attachment else { return }
        do { _ = try fileSharing(for: file, account: message.accountID) } catch { throw OMEMOError.unsupportedMessageUpdate }
    }

    /// Only for the stanza inside a validated own-server archive wrapper, never a live echo. An exact ciphertext match
    /// proves this is our saved send, so untrusted outer IDs alone cannot promote an intention to server acceptance.
    public func reconcileArchivedOutgoing(account: String, message: XMPPEncryptedMessage) async throws -> Bool {
        guard message.provenance == .sentCarbon, bare(message.from) == account, let recipient = message.to else { return false }
        if let intention = try await store.message(accountID: account, messageID: message.id),
           intention.isOutgoing, intention.senderID == account, intention.chatID == bare(recipient),
           let wire = try await store.encryptedOutgoing(accountID: account, messageID: message.id) {
            let saved = try JSONDecoder().decode(PreparedEnvelope.self, from: wire)
            guard saved.envelope == message.envelope else { return false }
            _ = try await store.reconcileArchivedOutgoing(accountID: account, messageID: message.id, expectedEncryptedWire: wire)
            return true
        }
        if let update = try await store.update(accountID: account, updateID: message.id), update.chatID == bare(recipient),
           let wire = try await store.updateWire(accountID: account, updateID: message.id) {
            guard savedEnvelope(wire) == message.envelope else { return false }
            _ = try await store.reconcileArchivedUpdate(accountID: account, updateID: message.id, expectedWire: wire)
            return true
        }
        return false
    }

    // A sealed update wire is a prepared envelope (reactions) or a bare envelope (key transports).
    nonisolated func savedEnvelope(_ wire: Data) -> XMPPOMEMOEnvelope? {
        (try? JSONDecoder().decode(PreparedEnvelope.self, from: wire))?.envelope ?? (try? JSONDecoder().decode(XMPPOMEMOEnvelope.self, from: wire))
    }

    // Also what a device ID given up since sent, proved by the exact ciphertext.
    func isOwnSend(_ message: XMPPEncryptedGroupMessage, account: String, localID: UInt32) async throws -> Bool {
        guard message.sender == account else { return false }
        if message.envelope.senderDeviceID == localID { return true }
        var wire = try await store.encryptedOutgoing(accountID: account, messageID: message.id)
        if wire == nil { wire = try await store.updateWire(accountID: account, updateID: message.id) }
        return wire.flatMap(savedEnvelope) == message.envelope
    }
}
