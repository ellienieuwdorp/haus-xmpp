import Foundation
import MessageStore
import XMPPProtocol

extension StoredMessage {
    /// Whether a reaction, edit or retraction may name this message inside an envelope. OMEMO 2 authenticates the ID it is
    /// named by. One sent in legacy OMEMO has only its stanza's, which the caller checks to name one stored message.
    public var takesEncryptedUpdates: Bool {
        encryptionProfile == XMPPOMEMOProfile.modern.rawValue ? wireIDAuthenticated : encryptionProfile == XMPPOMEMOProfile.legacy.rawValue
    }
}

extension OMEMOService {
    // A correction has a body, so it is encrypted for legacy peers too (`plain` is nil) and its reference rides
    // outside.
    struct PendingUpdate {
        let id: String; let chatID: String; let kind: StoredUpdate.Kind
        var privateKey: String?
        let plain: (() throws -> String)?
        let plaintext: (_ modern: Bool) throws -> Data
        var dropsLinkPreview: (_ modern: Bool) -> Bool = { _ in false }
    }

    // Every queued update a pass may seal: reactions, receipts and markers (unless deferred), retractions, then
    // corrections.
    func pendingUpdates(account: String, deferringReceipts: Bool) async throws -> [PendingUpdate] {
        var queued: [PendingUpdate] = try await store.queuedReactions(accountID: account).map { update in
            PendingUpdate(id: update.id, chatID: update.chatID, kind: .reaction,
                          plain: { try XMPPClient.reactionXML(to: update.chatID, targetID: update.targetWireID, reactions: update.reactions,
                                                              id: update.id) },
                          plaintext: { _ in try EncryptedContent.encodeReaction(targetWireID: update.targetWireID, reactions: update.reactions, sender: account,
                                                                                recipient: update.chatID, originID: update.id, modern: true) })
        }
        queued += try await (deferringReceipts ? [] : store.queuedReceipts(accountID: account)).compactMap { update -> PendingUpdate? in
            guard let target = update.targetWireID else { return nil }
            let kind: MessageContent.Receipt.Kind = update.kind == .marker ? .displayed : .delivered
            return PendingUpdate(id: update.id, chatID: update.chatID, kind: update.kind,
                                 privateKey: update.targetMessageID.map(AccountEncryptionState.receiptKey),
                                 plain: { try XMPPClient.receiptXML(to: update.chatID, targetID: target, kind: kind, id: update.id) },
                                 plaintext: { _ in
                                     try EncryptedContent.encodeReceipt(targetWireID: target, kind: kind, sender: account, recipient: update.chatID,
                                                                        originID: update.id)
                                 })
        }
        queued += try await store.queuedUpdates(accountID: account, kind: .retraction).compactMap { update in
            guard let target = update.targetWireID else { return nil }
            return PendingUpdate(id: update.id, chatID: update.chatID, kind: .retraction,
                                 plain: { try XMPPClient.retractionXML(to: update.chatID, targetID: target, id: update.id) },
                                 plaintext: { _ in try EncryptedContent.encodeRetraction(targetWireID: target, sender: account, recipient: update.chatID,
                                                                                         originID: update.id, modern: true) })
        }
        for update in try await store.queuedUpdates(accountID: account, kind: .correction) {
            guard let target = update.targetWireID, let payload = update.payload,
                  let body = MessageEvent.correctionBody(payload) else { continue }
            let linkMetadata = MessageEvent.correctionLinkPreview(payload)?.metadata
            // Editing a caption re-sends the same file reference: a peer that replaces the whole message keeps the attachment.
            var attachment: StoredAttachment?
            if let id = update.targetMessageID { attachment = try await store.message(accountID: account, messageID: id)?.attachment }
            queued.append(PendingUpdate(id: update.id, chatID: update.chatID, kind: .correction, plain: nil,
                                        plaintext: { [attachment] modern in
                                            // A file that can't be shared again holds only this edit.
                                            let file = try attachment.map { try self.fileSharing(for: $0, account: account) }
                                            return try EncryptedContent.encode(body: body, reply: nil, sender: account, recipient: update.chatID,
                                                                               modern: modern, originID: update.id, fileSharing: file,
                                                                               correction: MessageEvent.wireID(of: target), linkMetadata: linkMetadata)
                                        },
                                        dropsLinkPreview: { [attachment] modern in
                                            linkMetadata.map {
                                                !EncryptedContent.linkMetadataRides($0, body: body, modern: modern, fileSharing: attachment != nil)
                                            } ?? false
                                        }))
        }
        return queued
    }

    func queueMessageUpdateLocked(account: String, chatID: String, messageID: String, kind: StoredUpdate.Kind,
                                  body: String) async throws -> String {
        let (_, state) = try await load(account)
        let isGroup = state.groupRooms[chatID] != nil
        guard let profile = isGroup ? .modern : state.profiles[chatID],
              let target = try await store.message(accountID: account, messageID: messageID),
              target.chatID == chatID, target.isOutgoing, target.senderID == account,
              profile == .legacy || (isGroup ? target.encryptionProfile == XMPPOMEMOProfile.modern.rawValue && !target.wireIDAuthenticated
                  : target.takesEncryptedUpdates),
              // Until a room returns the message, nobody in it can tell which one an update means.
              let wireID = isGroup ? try await store.reactionReference(accountID: account, messageID: messageID) : target.wireID,
              try await store.reactionTarget(accountID: account, chatID: chatID, wireID: wireID)?.id == target.id
        else { throw OMEMOError.unsupportedMessageUpdate }
        if kind == .correction { try requireFileKeys(of: target) }
        let id = UUID().uuidString
        // An edit sends the whole message: the shown preview goes along only while its link stays in the text and the
        // chat is modern; otherwise the correction removes it on both sides.
        var preview: StoredLinkPreview?
        if kind == .correction, profile == .modern,
           let shown = try await target.applying(store.events(accountID: account, chatID: chatID, messageID: messageID)).linkPreview,
           EncryptedContent.linkMetadataRides(shown.metadata, body: body, modern: true, fileSharing: target.attachment != nil) {
            preview = StoredLinkPreview(shown.metadata, source: .own)
        }
        do {
            let enqueue: @Sendable (isolated MessageStore) throws -> Bool = { [preview] store in
                try store.enqueueMessageUpdate(accountID: account, id: id, kind: kind, chatID: chatID, targetMessageID: messageID, body: body,
                                               linkPreview: preview)
            }
            _ = kind == .retraction ? try await queuePrivate(id, chatID: chatID, account: account, enqueue) : try await enqueue(store)
        } catch MessageStoreError.invalidValue { throw OMEMOError.unsupportedMessageUpdate }
        return id
    }

    func queueReactionsLocked(account: String, chatID: String, messageID: String, reactions: [String]) async throws -> String {
        let (_, state) = try await load(account)
        if state.groupRooms[chatID] != nil {
            return try await queueGroupReactionsLocked(account: account, room: chatID, messageID: messageID, reactions: reactions)
        }
        // Legacy peers (Conversations) only accept plain XEP-0444.
        guard let profile = state.profiles[chatID],
              let target = try await store.message(accountID: account, messageID: messageID),
              target.chatID == chatID, let wireID = target.wireID,
              profile == .legacy || target.takesEncryptedUpdates,
              let unique = try await store.reactionTarget(accountID: account, chatID: chatID, wireID: wireID), unique.id == target.id
        else { throw OMEMOError.unsupportedEncryptedReactions }
        let values = try ReactionContent.normalized(reactions)
        let update = StoredReactionUpdate(id: UUID().uuidString, accountID: account, chatID: chatID,
                                           targetMessageID: messageID, targetWireID: wireID, actorID: account,
                                           reactions: values, createdAt: Date())
        _ = try await queuePrivate(update.id, chatID: chatID, account: account) { try $0.enqueueReaction(update) }
        return update.id
    }

    func queueReceiptLocked(account: String, chatID: String, messageID: String, kind: StoredUpdate.Kind) async throws -> String? {
        let (_, state) = try await load(account)
        guard state.groupRooms[chatID] == nil, state.profiles[chatID] != nil else { return nil }
        do {
            return try await queuePrivate(AccountEncryptionState.receiptKey(messageID), chatID: chatID, account: account) {
                try $0.enqueueReceipt(accountID: account, chatID: chatID, targetMessageID: messageID, kind: kind)
            }
        } catch MessageStoreError.invalidValue { return nil }
    }

    // The client checks a room and its members before it writes, and reports those failures only as `XMPPGroupError`.
    func endFailedSubmission(of claim: UpdateSubmission, account: String, error: any Error) async throws {
        if error is XMPPGroupError {
            try await store.releaseUnsentUpdateSubmission(accountID: account, updateID: claim.update.id, attemptID: claim.attemptID)
        } else {
            try await store.finishUpdateSubmission(accountID: account, updateID: claim.update.id, attemptID: claim.attemptID)
        }
    }

    /// The plain XEP-0424 twin of `receivePlaintextReaction`: server-authenticated actor, untrusted target.
    @discardableResult
    public func receivePlaintextRetraction(account: String, retraction: XMPPRetraction, sentAt: Date? = nil) async throws -> Bool {
        let actor = bare(retraction.from)
        let peer = actor == account ? bare(retraction.to ?? "") : actor
        guard !actor.isEmpty, !peer.isEmpty else { return false }
        let event = MessageEvent(id: retraction.id, chatID: peer, actorID: actor, targetWireID: retraction.targetID, kind: .retraction,
                                 payload: retraction.isModeration ? MessageEvent.moderation : "{}", updatedAt: min(sentAt ?? Date(), Date()))
        do { try await store.recordEvent(accountID: account, event: event, groupRoom: retraction.isModeration ? peer : nil) }
        catch MessageStoreError.invalidValue { return false }
        if actor == account, let update = try await store.update(accountID: account, updateID: retraction.id), update.kind == .retraction,
           update.chatID == peer, update.targetWireID == retraction.targetID,
           let wire = try await store.updateWire(accountID: account, updateID: retraction.id) {
            // Left unreconciled, the update is sent again, and a second retraction changes nothing.
            _ = try? await store.reconcileArchivedUpdate(accountID: account, updateID: retraction.id, expectedWire: wire)
        }
        return true
    }
}
