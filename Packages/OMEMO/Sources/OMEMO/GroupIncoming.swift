import Foundation
import MessageStore
import XMPPProtocol

extension OMEMOService {
    func settleStoredCopy(_ message: XMPPEncryptedGroupMessage, account: String, digest: String, stanzaID: String, sentAt: Date?) async throws {
        try await store.bindArchivedGroupReference(accountID: account, sender: message.sender, digest: digest, room: message.room, stanzaID: stanzaID)
        guard let sentAt, message.provenance != .liveOccupant else { return }
        try await store.correctTime(accountID: account, sender: message.sender, digest: digest, stanzaID: stanzaID, archivedAt: sentAt)
    }

    // The sender is the occupant's real address, vouched for by its device key and the envelope's `from`; the store holds
    // an edit or a retraction to that sender's own messages.
    func interpretGroup(_ content: EncryptedContent, message: XMPPEncryptedGroupMessage, account: String, digest: String,
                        sentAt: Date) throws -> DecryptedIncoming {
        let date = min(content.timestamp ?? sentAt, Date())
        if let update = content.reaction {
            return DecryptedIncoming(reaction: AuthenticatedReaction(id: content.originID ?? digest, chatID: message.room, actorID: message.sender,
                                                                     targetWireID: update.targetWireID, reactions: update.reactions, updatedAt: date))
        }
        if let target = content.retraction {
            return DecryptedIncoming(event: MessageEvent(id: content.originID ?? digest, chatID: message.room, actorID: message.sender,
                                                         targetWireID: target, kind: .retraction, payload: "{}", updatedAt: date))
        }
        if content.ignoresReaction, content.body.isEmpty { return DecryptedIncoming() }
        let messageID = content.originID ?? message.id
        if let target = content.correction {
            // An edit projects onto the original bubble, never a second bubble.
            let preview = content.linkMetadata.map { StoredLinkPreview($0, source: .sender) }
            guard let reference = MessageEvent.roomReference(sender: message.sender, id: target),
                  let payload = try? MessageEvent.correctionPayload(content.body, linkPreview: preview) else { throw OMEMOError.invalidContent }
            return DecryptedIncoming(event: MessageEvent(id: messageID, chatID: message.room, actorID: message.sender, targetWireID: reference,
                                                         kind: .correction, payload: payload, updatedAt: date))
        }
        guard !content.body.isEmpty || content.fileSharing != nil else { throw OMEMOError.invalidContent }
        var stored = StoredMessage(
            id: IncomingMessageID.next(), accountID: account, chatID: message.room, senderID: message.sender, body: content.body, sentAt: sentAt,
            isOutgoing: message.sender == account, reply: content.reply, encryptionProfile: "modern",
            wireID: MessageEvent.roomReference(sender: message.sender, id: messageID),
            attachment: try content.fileSharing.map { try storedAttachment($0, account: account) },
            linkPreview: content.linkMetadata.map { StoredLinkPreview($0, source: .sender) })
        stored.timeSource = message.provenance == .liveOccupant ? .delivery : .archive
        return DecryptedIncoming(stored: stored)
    }
}
