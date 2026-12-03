import Foundation
import CryptoKit
import MessageStore
import OMEMOCrypto
import XMPPProtocol

public protocol OMEMOGroupTransport: OMEMOTransport {
    func refreshGroupRoom(_ room: String) async throws -> XMPPGroupRoomSnapshot
}
extension XMPPClient: OMEMOGroupTransport {}

public struct PreparedGroupMessage: Sendable {
    public let envelope: XMPPOMEMOEnvelope
    public let members: [String]
}

public struct GroupEncryptionOverview: Sendable {
    public let room: XMPPGroupRoomSnapshot
    public let devices: [EncryptionDevice]
    let account: String
    /// As in group sends, a rejected own device is left out and does not hold the group.
    public var needsTrust: Bool { devices.contains { !$0.trust.permitsEncryption && !$0.isLeftOutOfGroups(account: account) } }
}

struct RetainedGroupEnvelope: Codable {
    let message: XMPPEncryptedGroupMessage
    let sentAt: Date
    // False when the stored row lacks the `<body/>` hint; a retry then counts the message as a bubble.
    private(set) var recordsBubbleHint = true

    init(message: XMPPEncryptedGroupMessage, sentAt: Date) { self.message = message; self.sentAt = sentAt }
    private enum CodingKeys: String, CodingKey { case message, sentAt }
    private enum MessageKeys: String, CodingKey { case hasFallbackBody }
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        message = try values.decode(XMPPEncryptedGroupMessage.self, forKey: .message)
        sentAt = try values.decode(Date.self, forKey: .sentAt)
        recordsBubbleHint = try values.nestedContainer(keyedBy: MessageKeys.self, forKey: .message).contains(.hasFallbackBody)
    }
}

extension OMEMOService {
    public func localIdentity(account: String, profile: XMPPOMEMOProfile) async throws -> (deviceID: UInt32, fingerprint: String) {
        let (_, state) = try await load(account)
        let local = try engine(state, profile)
        return (local.deviceID, try OMEMOEngine.fingerprintBytes(for: local.identityKey, profile: profile.crypto).map { String(format: "%02x", $0) }.joined())
    }
    public func knownGroupRooms(account: String) async throws -> [String: [String]] {
        let (_, state) = try await load(account)
        return state.groupRooms
    }

    public func cachedGroupDevices(account: String, room: String) async throws -> [EncryptionDevice] {
        let (_, state) = try await load(account)
        var identities = Set(state.groupRooms[room] ?? [])
        for pending in try await store.pendingEncryptedIncomingSummaries(accountID: account)
        where pending.room == room && pending.roomSender == pending.sender {
            identities.insert(pending.sender)
        }
        return state.devices.filter { $0.profile == .modern && identities.contains($0.jid) }
    }

    /// Discovers every member, including offline members, without approving any fingerprint.
    public func refreshGroupDevices(account: String, room: String, transport: any OMEMOGroupTransport) async throws -> GroupEncryptionOverview {
        try await gate.run { try await self.refreshGroupLocked(account: account, room: room, transport: transport) }
    }
    func refreshGroupLocked(account: String, room: String, transport: any OMEMOGroupTransport) async throws -> GroupEncryptionOverview {
        let snapshot = try await transport.refreshGroupRoom(room)
        guard snapshot.room == room, snapshot.members.contains(account), snapshot.members.count <= 100 else { throw XMPPGroupError.incompleteMembership }
        let owners = Array(Set(snapshot.members + [account])).sorted()
        var confirmed = snapshot
        freshDevices.forgetHeld(try await load(account).1, account: account)
        if !freshDevices.current(owners, account: account, profile: .modern, epoch: await transport.omemoDeviceEpoch(), noOtherVersionOnly: true) {
            try await refreshMembersLocked(owners, account: account, transport: transport)
            // The members must not have changed while their devices were read.
            confirmed = try await transport.refreshGroupRoom(room)
            guard confirmed.members == snapshot.members else { throw XMPPGroupError.membershipChanged }
        }
        let (revision, old) = try await load(account)
        var state = old
        state.groupRooms[room] = snapshot.members
        try await save(state, revision: revision, account: account)
        let devices = state.devices.filter { snapshot.members.contains($0.jid) && $0.profile == .modern && $0.active }
        return GroupEncryptionOverview(room: confirmed, devices: devices, account: account)
    }

    /// Seals an already durable message intention. Membership and recipient fingerprints are stored with the
    /// immutable ciphertext and the ratchet advancement in one transaction.
    public func prepareGroupMessage(account: String, messageID: String, room: String, transport: any OMEMOGroupTransport) async throws {
        try await gate.run {
            let overview = try await self.refreshGroupLocked(account: account, room: room, transport: transport)
            guard overview.room.joined else { throw XMPPGroupError.notJoined }
            guard let message = try await self.store.message(accountID: account, messageID: messageID),
                  message.chatID == room, message.senderID == account, message.isOutgoing else { throw OMEMOError.invalidContent }
            let (revision, old) = try await self.load(account)
            var state = old
            let recipients = try await self.groupRecipients(state: state, members: overview.room.members, account: account)
            if let wire = try await self.store.encryptedOutgoing(accountID: account, messageID: messageID) {
                let saved = try JSONDecoder().decode(PreparedEnvelope.self, from: wire)
                guard saved.groupMembers == overview.room.members, saved.envelope.profile == .modern,
                      saved.recipientIdentities.sorted() == recipients.map(\.id).sorted() else { throw OMEMOError.recipientSetChanged }
                return
            }
            let plaintext = try EncryptedContent.encode(body: message.body, reply: message.reply, sender: account,
                                                        recipient: room, modern: true, originID: message.id,
                                                        fileSharing: message.attachment.map { try self.fileSharing(for: $0, account: account) },
                                                        linkMetadata: message.linkPreview?.metadata)
            var saved = try await self.sealForRecipients(plaintext, profile: .modern, accepted: recipients, state: &state)
            saved.groupMembers = overview.room.members
            // Rooms are always modern; a reply or preview that still cannot ride leaves the bubble too.
            let droppedReply = message.attachment != nil && message.reply.map { !EncryptedContent.fileCarries($0, modern: true) } == true
            let droppedLinkPreview = message.linkPreview.map {
                !EncryptedContent.linkMetadataRides($0.metadata, body: message.body, modern: true, fileSharing: message.attachment != nil)
            } ?? false
            try await self.store.sealQueuedOutgoing(accountID: account, messageID: messageID, profile: "modern",
                expectedRevision: revision, state: self.encode(state, account: account), wire: JSONEncoder().encode(saved), authenticateWireID: false,
                clearReply: droppedReply, clearLinkPreview: droppedLinkPreview)
        }
    }

    /// Refreshes complete membership and devices immediately before submitting saved ciphertext.
    /// The transport must additionally compare expectedMembers at its final room send boundary.
    public func outgoingGroupEnvelope(account: String, messageID: String, room: String,
                                       transport: any OMEMOGroupTransport) async throws -> PreparedGroupMessage {
        try await gate.run {
            let overview = try await self.refreshGroupLocked(account: account, room: room, transport: transport)
            guard overview.room.joined else { throw XMPPGroupError.notJoined }
            guard let message = try await self.store.message(accountID: account, messageID: messageID), message.chatID == room,
                  message.isOutgoing, message.senderID == account,
                  let wire = try await self.store.encryptedOutgoing(accountID: account, messageID: messageID) else { throw OMEMOError.invalidContent }
            let saved = try JSONDecoder().decode(PreparedEnvelope.self, from: wire)
            let (_, state) = try await self.load(account)
            let recipients = try await self.groupRecipients(state: state, members: overview.room.members, account: account)
            guard saved.envelope.profile == .modern, saved.groupMembers == overview.room.members,
                  saved.recipientIdentities.sorted() == recipients.map(\.id).sorted() else { throw OMEMOError.recipientSetChanged }
            return PreparedGroupMessage(envelope: saved.envelope, members: overview.room.members)
        }
    }

    func groupRecipients(state: AccountEncryptionState, members: [String], account: String) throws -> [EncryptionDevice] {
        guard members.contains(account), Set(members).count == members.count else { throw XMPPGroupError.incompleteMembership }
        // A rejected own device is left out, as in 1:1 chats. Another member's rejected device blocks the whole group
        // (no undisclosed partial recipient set); undecided devices, own ones and changed own identities included,
        // still need review.
        let recipients = state.devices.filter { members.contains($0.jid) && $0.profile == .modern && $0.active
                                                && !$0.isLeftOutOfGroups(account: account) }
        guard recipients.allSatisfy({ $0.trust.permitsEncryption }) else { throw OMEMOError.trustRequired }
        try state.requireDevices(of: members, .modern)
        for member in members where member != account {
            guard recipients.contains(where: { $0.jid == member }) else { throw OMEMOError.noDevices }
        }
        guard !recipients.isEmpty, recipients.count <= 1024 else { throw OMEMOError.noDevices }
        return recipients
    }

    public func receiveGroup(account: String, message: XMPPEncryptedGroupMessage, transport: any OMEMOGroupTransport,
                              sentAt: Date? = nil) async throws -> Bool {
        try await gate.run { try await self.receiveGroupLocked(account: account, message: message, transport: transport, sentAt: sentAt) }
    }
    func receiveGroupLocked(account: String, message: XMPPEncryptedGroupMessage, transport: any OMEMOGroupTransport,
                            sentAt: Date?) async throws -> Bool {
        guard message.envelope.profile == .modern, message.envelope.payload != nil,
              message.occupant.hasPrefix(message.room + "/"), bare(message.sender) == message.sender else { throw OMEMOError.invalidContent }
        let (_, first) = try await load(account)
        let localID = try localDeviceID(first, .modern)
        if message.sender == account, message.envelope.senderDeviceID == localID {
            return try await reconcileGroupEcho(account: account, message: message)
        }
        let keys = message.envelope.keys.filter { $0.recipientJID == account && $0.deviceID == localID }
        if keys.count != 1 {
            // Same rule as a direct envelope: a would-be bubble leaves a durable placeholder before the error.
            let reason: UnreadableReason = keys.isEmpty ? .notForThisDevice : .malformedContent
            if Self.expectsBubble(message) {
                _ = try await store.recordUnreadableMessage(groupPlaceholder(for: message, account: account, reason: reason, sentAt: sentAt,
                                                                             key: .ciphertext(sender: message.sender, digest: try unaddressedGroupDigest(message))))
            }
            throw keys.isEmpty ? OMEMOError.notForThisDevice : OMEMOError.undecryptable
        }
        let digest = try groupDigest(message, key: keys[0])
        if try await store.hasEncryptedIncoming(accountID: account, sender: message.sender, digest: digest) {
            if let stanzaID = message.roomStanzaID {
                try await store.bindArchivedGroupReference(accountID: account, sender: message.sender, digest: digest, room: message.room, stanzaID: stanzaID)
            }
            return false
        }
        let pending = try await store.pendingEncryptedIncoming(accountID: account, sender: message.sender, digest: digest)
        var retained = try pending.map { try JSONDecoder().decode(RetainedGroupEnvelope.self, from: $0.wire) }
            ?? RetainedGroupEnvelope(message: message, sentAt: sentAt ?? Date())
        if let pending, let sentAt, message.provenance != .liveOccupant,
           retained.message.sender == message.sender, retained.message.room == message.room,
           retained.message.envelope == message.envelope {
            retained = RetainedGroupEnvelope(message: message, sentAt: sentAt)
            guard try await store.replacePendingEncryptedIncomingContext(accountID: account, sender: message.sender, digest: digest,
                expectedWire: pending.wire, wire: JSONEncoder().encode(retained)) else { throw OMEMOError.stateUnavailable }
        }
        // Retention is decided before any network await or trust wait: stale membership, an unknown or unapproved
        // sender device all retain first; a known member with an approved device decrypts without the extra write.
        func senderDevice(_ state: AccountEncryptionState) -> EncryptionDevice? {
            state.devices.last { $0.jid == message.sender && $0.deviceID == message.envelope.senderDeviceID && $0.profile == .modern }
        }
        let storedMembers = first.groupRooms[message.room]
        let known = senderDevice(first)
        // A rejected device is final at once, before any room read.
        if known?.trust == .rejected {
            return try await recordRejectedGroupDevice(account: account, message: message, digest: digest, sentAt: retained.sentAt)
        }
        let membershipStale = storedMembers == nil || (message.provenance == .liveOccupant && !(storedMembers?.contains(message.sender) ?? false))
        let retentionSkipped = pending == nil && !membershipStale && storedMembers?.contains(account) == true
            && known?.trust.permitsEncryption == true
        // A would-be bubble waiting for trust or keys alerts without content. Stale membership alone does not alert
        // (the room read usually lets it decrypt); `hold` adds the alert if the read shows it does wait.
        let alert = message.sender == account || !Self.expectsBubble(message) ? nil
            : PendingNotificationContext(chatID: message.room, sentAt: retained.sentAt)
        let context = retained
        // Past a retention limit the store records this instead, in the same transaction (see `receiveLocked`).
        let overflowPlaceholder = Self.expectsBubble(message)
            ? groupPlaceholder(for: message, account: account, reason: .retentionLimit, sentAt: retained.sentAt,
                               key: .ciphertext(sender: message.sender, digest: digest)) : nil
        func retain(_ reason: PendingEncryptedReason, notification: PendingNotificationContext?, approved: Bool = false) async throws -> Bool {
            try await store.retainEncryptedIncoming(accountID: account, sender: message.sender, digest: digest, wire: JSONEncoder().encode(context),
                                                    reason: reason, notification: notification,
                                                    overflow: RetentionOverflow(chatID: message.room, placeholder: overflowPlaceholder, senderApproved: approved))
        }
        if pending == nil, !retentionSkipped {
            // An approved device's copy waits only for the room read: the account ceiling alone bounds it.
            let approved = known?.trust.permitsEncryption == true
            guard try await retain(known != nil ? .trustPending : .keysPending, notification: approved ? nil : alert, approved: approved) else { return false }
        }
        // False when a limit gave the ciphertext its final outcome instead of keeping it.
        func hold(_ reason: PendingEncryptedReason) async throws -> Bool {
            if retentionSkipped { return try await retain(reason, notification: alert) }
            try await store.classifyPendingEncryptedIncoming(accountID: account, sender: message.sender, digest: digest, reason: reason,
                                                             notification: pending == nil ? alert : nil)
            return true
        }
        var refreshedMembers: [String]?
        if membershipStale {
            refreshedMembers = try await refreshGroupLocked(account: account, room: message.room, transport: transport).room.members
        }
        if known == nil {
            // Only the sender device is unknown (or the room refresh did not cover this sender): one device list and one
            // bundle, which also covers historical senders who have left the room.
            let current = refreshedMembers == nil ? first : try await load(account).1
            let coveredByRoomRefresh = refreshedMembers?.contains(message.sender) ?? false
            if senderDevice(current) == nil, !coveredByRoomRefresh, message.provenance != .liveOccupant || refreshedMembers == nil {
                try await refreshSenderDeviceLocked(account: account, owner: message.sender, deviceID: message.envelope.senderDeviceID,
                                                    profile: .modern, transport: transport)
            }
        }
        do {
            let (revision, old) = try await load(account)
            var state = old
            guard let members = state.groupRooms[message.room], members.contains(account), (message.provenance != .liveOccupant || members.contains(message.sender)) else { throw XMPPGroupError.incompleteMembership }
            guard let device = senderDevice(state) else {
                guard try await hold(.keysPending) else { return false }
                throw OMEMOError.trustRequired
            }
            if device.trust == .rejected {
                return try await recordRejectedGroupDevice(account: account, message: message, digest: digest, sentAt: retained.sentAt)
            }
            guard device.trust.permitsEncryption else {
                guard try await hold(.trustPending) else { return false }
                throw OMEMOError.trustRequired
            }
            let local = try engine(state, .modern)
            guard local.deviceID == localID else { throw OMEMOError.stateUnavailable }
            let address = DeviceAddress(jid: message.sender, deviceID: device.deviceID)
            try local.trustIdentity(device.identityKey, for: address, resetSession: device.identityChanged)
            if let index = state.devices.firstIndex(where: { $0.id == device.id }) { state.devices[index].identityChanged = false }
            let key = keys[0]
            let stored: StoredMessage?
            let reaction: AuthenticatedReaction?
            var isCorrection = false
            do {
                let material = try local.decrypt(RatchetCiphertext(data: key.data, isPreKey: key.keyExchange), from: address)
                let plaintext = try PayloadCrypto.open(SealedPayload(payload: message.envelope.payload!, keyMaterial: material, iv: nil), profile: .modern)
                let content = try EncryptedContent.decode(plaintext, sender: message.sender, recipient: message.room, modern: true,
                                                          sendingTime: retained.sentAt, requireGroupAffixes: true)
                if let update = content.reaction {
                    stored = nil
                    reaction = AuthenticatedReaction(id: content.originID ?? digest, chatID: message.room, actorID: message.sender,
                        targetWireID: update.targetWireID, reactions: update.reactions,
                        updatedAt: min(content.timestamp ?? retained.sentAt, Date()))
                } else if content.retraction != nil || content.ignoresReaction && content.body.isEmpty {
                    stored = nil; reaction = nil
                } else {
                    // A room correction is stored as a new row; only its alert as a new message is suppressed.
                    isCorrection = content.correction != nil
                    stored = try groupMessage(content, from: message, account: account, sentAt: retained.sentAt)
                    reaction = nil
                }
            } catch is SendingTimeOutsideWindow {
                // Context, not ciphertext: stays retained for a validated archive stamp (written below if retention was skipped).
                throw OMEMOError.invalidContent
            } catch let error as OMEMOCryptoError where error != .invalidSnapshot {
                // A placeholder or a wait for review, with no group reference and no committed ratchet.
                return try await settleGroupDecryptFailure(error, message: message, sentAt: retained.sentAt, in: FailedDecrypt(account: account,
                    digest: digest, alert: pending == nil ? alert : nil, retain: retentionSkipped ? retain : nil, transport: transport))
            } catch OMEMOError.invalidContent {
                try await recordGroupDecryptFailure(account: account, message: message, digest: digest, sentAt: retained.sentAt)
                throw OMEMOError.undecryptable
            }
            var control: EncryptionControl?
            if key.keyExchange {
                let response = try local.encrypt(Data(repeating: 0, count: 32), to: address)
                let envelope = XMPPOMEMOEnvelope(profile: .modern, senderDeviceID: local.deviceID,
                    keys: [XMPPOMEMOKey(recipientJID: message.sender, deviceID: device.deviceID, keyExchange: response.isPreKey, data: response.data)], payload: nil)
                control = EncryptionControl(id: UUID().uuidString, recipient: message.sender, wire: try encodeWire(envelope))
                state.pendingBundlePublications.insert("modern")
            }
            try local.replenishPreKeys()
            state.engines["modern"] = try local.snapshot()
            do {
                try await store.commitEncryptedIncoming(accountID: account, sender: message.sender, digest: digest, expectedRevision: revision,
                    state: encode(state, account: account), message: stored, control: control, reaction: reaction, groupRoom: message.room,
                    roomStanzaID: stored == nil ? nil : message.roomStanzaID, groupMembers: members, correctsEarlierMessage: isCorrection)
            } catch { forgetState(account); throw error }
            committed(state, revision: revision, account: account)
            if key.keyExchange { try? await flushBundlePublicationsLocked(account: account, transport: transport) }
            return true
        } catch let failure {
            // As in `receiveLocked`: a failure without a durable outcome after skipped retention keeps the ciphertext,
            // unless storage itself fails, in which case the caller must not acknowledge the stanza.
            if retentionSkipped, !Self.leavesDurableOutcome(failure) {
                let kept: Bool
                do { kept = try await retain(.trustPending, notification: nil, approved: true) } catch { throw failure }
                if !kept { return false }
            }
            throw failure
        }
    }
    private func groupMessage(_ content: EncryptedContent, from message: XMPPEncryptedGroupMessage, account: String, sentAt: Date) throws -> StoredMessage {
        guard !content.body.isEmpty || content.fileSharing != nil else { throw OMEMOError.invalidContent }
        return StoredMessage(id: UUID().uuidString, accountID: account, chatID: message.room, senderID: message.sender,
                             body: content.body, sentAt: sentAt, isOutgoing: message.sender == account, reply: content.reply,
                             encryptionProfile: "modern", wireID: nil, wireIDAuthenticated: false,
                             attachment: try content.fileSharing.map { try storedAttachment($0, account: account) },
                             linkPreview: content.linkMetadata.map { StoredLinkPreview($0, source: .sender) })
    }
    public func hasDurableGroupDisposition(account: String, message: XMPPEncryptedGroupMessage) async throws -> Bool {
        let (_, state) = try await load(account)
        let localID = try localDeviceID(state, .modern)
        if message.sender == account, message.envelope.senderDeviceID == localID { return true }
        let keys = message.envelope.keys.filter { $0.recipientJID == account && $0.deviceID == localID }
        if keys.count != 1 {
            guard Self.expectsBubble(message) else { return true }
            return try await store.hasEncryptedIncoming(accountID: account, sender: message.sender, digest: try unaddressedGroupDigest(message))
        }
        let digest = try groupDigest(message, key: keys[0])
        if try await store.hasEncryptedIncoming(accountID: account, sender: message.sender, digest: digest) { return true }
        return try await store.pendingEncryptedIncoming(accountID: account, sender: message.sender, digest: digest) != nil
    }
    func unaddressedGroupDigest(_ message: XMPPEncryptedGroupMessage) throws -> String {
        let direct = XMPPEncryptedMessage(id: message.id, from: message.sender, to: message.room, originID: nil, envelope: message.envelope)
        let inner = try unaddressedDigest(direct)
        return SHA256.hash(data: Data((message.room + "\u{0}" + inner).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func groupPlaceholder(for message: XMPPEncryptedGroupMessage, account: String, reason: UnreadableReason, sentAt: Date?,
                                  key: UnreadableMessage.Key) -> UnreadableMessage {
        UnreadableMessage(accountID: account, chatID: message.room, senderID: message.sender, isOutgoing: message.sender == account,
                          sentAt: sentAt ?? Date(), reason: reason, key: key)
    }
    // Never decrypted, never alerts; removes any retained copy.
    private func recordRejectedGroupDevice(account: String, message: XMPPEncryptedGroupMessage, digest: String, sentAt: Date) async throws -> Bool {
        if Self.expectsBubble(message) {
            try await store.recordUnreadableMessage(groupPlaceholder(for: message, account: account, reason: .rejectedDevice, sentAt: sentAt,
                                                                     key: .ciphertext(sender: message.sender, digest: digest)))
        } else {
            try await store.consumeUndecryptableIncoming(accountID: account, sender: message.sender, digest: digest)
        }
        return false
    }
    // Only for ciphertext this device will never read, never for storage, cancellation or state errors.
    func recordGroupDecryptFailure(account: String, message: XMPPEncryptedGroupMessage, digest: String, sentAt: Date?) async throws {
        try await store.recordUnreadableMessage(groupPlaceholder(for: message, account: account, reason: .decryptFailed, sentAt: sentAt,
                                                                 key: .ciphertext(sender: message.sender, digest: digest)))
    }
    private func groupDigest(_ message: XMPPEncryptedGroupMessage, key: XMPPOMEMOKey) throws -> String {
        let direct = XMPPEncryptedMessage(id: message.id, from: message.sender, to: message.room, originID: nil, envelope: message.envelope)
        let inner = try ciphertextDigest(direct, key: key)
        return SHA256.hash(data: Data((message.room + "\u{0}" + inner).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func queueGroupReactionsLocked(account: String, room: String, messageID: String, reactions: [String]) async throws -> String {
        guard let target = try await store.message(accountID: account, messageID: messageID), target.chatID == room,
              target.encryptionProfile == "modern", !target.wireIDAuthenticated,
              let reference = try await store.reactionReference(accountID: account, messageID: messageID),
              try await store.reactionTarget(accountID: account, chatID: room, wireID: reference)?.id == messageID else { throw OMEMOError.unsupportedEncryptedReactions }
        let update = StoredReactionUpdate(id: UUID().uuidString, accountID: account, chatID: room, targetMessageID: messageID,
            targetWireID: reference, actorID: account, reactions: try ReactionContent.normalized(reactions))
        _ = try await store.enqueueReaction(update, groupRoom: room)
        return update.id
    }

    public func prepareGroupReaction(account: String, updateID: String, room: String, transport: any OMEMOGroupTransport) async throws {
        try await gate.run { try await self.prepareGroupReactionLocked(account: account, updateID: updateID, room: room, transport: transport) }
    }
    private func prepareGroupReactionLocked(account: String, updateID: String, room: String, transport: any OMEMOGroupTransport) async throws {
        let overview = try await refreshGroupLocked(account: account, room: room, transport: transport)
        guard overview.room.joined else { throw XMPPGroupError.notJoined }
        guard let update = try await store.reactionUpdate(accountID: account, updateID: updateID), update.chatID == room, update.actorID == account,
              try await store.reactionTarget(accountID: account, chatID: room, wireID: update.targetWireID)?.id == update.targetMessageID else { throw OMEMOError.unsupportedEncryptedReactions }
        let (revision, old) = try await load(account)
        var state = old
        let recipients = try groupRecipients(state: state, members: overview.room.members, account: account)
        if let wire = try await store.updateWire(accountID: account, updateID: updateID) {
            let saved = try JSONDecoder().decode(PreparedEnvelope.self, from: wire)
            guard saved.groupMembers == overview.room.members, saved.envelope.profile == .modern,
                  saved.recipientIdentities.sorted() == recipients.map(\.id).sorted() else { throw OMEMOError.recipientSetChanged }
            return
        }
        let plaintext = try EncryptedContent.encodeReaction(targetWireID: update.targetWireID, reactions: update.reactions,
            sender: account, recipient: room, originID: update.id, modern: true)
        var saved = try sealForRecipients(plaintext, profile: .modern, accepted: recipients, state: &state)
        saved.groupMembers = overview.room.members
        try await store.sealQueuedUpdate(accountID: account, updateID: update.id, expectedRevision: revision,
            state: encode(state, account: account), wire: JSONEncoder().encode(saved))
    }
    func outgoingGroupReactionEnvelope(account: String, updateID: String, room: String, transport: any OMEMOGroupTransport) async throws -> PreparedGroupMessage {
        try await gate.run {
            try await self.prepareGroupReactionLocked(account: account, updateID: updateID, room: room, transport: transport)
            guard let wire = try await self.store.updateWire(accountID: account, updateID: updateID) else { throw OMEMOError.unavailable }
            let saved = try JSONDecoder().decode(PreparedEnvelope.self, from: wire)
            guard let members = saved.groupMembers else { throw OMEMOError.invalidContent }
            return PreparedGroupMessage(envelope: saved.envelope, members: members)
        }
    }

    private func reconcileGroupEcho(account: String, message: XMPPEncryptedGroupMessage) async throws -> Bool {
        if let update = try await store.reactionUpdate(accountID: account, updateID: message.id), update.chatID == message.room,
           update.actorID == account, let wire = try await store.updateWire(accountID: account, updateID: message.id) {
            let saved = try JSONDecoder().decode(PreparedEnvelope.self, from: wire)
            guard saved.groupMembers != nil, saved.envelope == message.envelope else { return false }
            _ = try await store.reconcileArchivedUpdate(accountID: account, updateID: message.id, expectedWire: wire)
            return false
        }
        guard let intention = try await store.message(accountID: account, messageID: message.id), intention.chatID == message.room,
              intention.senderID == account, intention.isOutgoing,
              let wire = try await store.encryptedOutgoing(accountID: account, messageID: message.id) else { return false }
        let saved = try JSONDecoder().decode(PreparedEnvelope.self, from: wire)
        guard saved.groupMembers != nil, saved.envelope == message.envelope else { return false }
        _ = try await store.reconcileArchivedOutgoing(accountID: account, messageID: message.id, expectedEncryptedWire: wire, groupRoom: message.room, roomStanzaID: message.roomStanzaID)
        return false
    }
}
