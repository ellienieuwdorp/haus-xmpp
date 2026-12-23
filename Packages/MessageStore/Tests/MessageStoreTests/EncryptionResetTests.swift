import Foundation
import Testing
@testable import MessageStore

// `resetEncryption`: what starting encryption over after a lost wrapping key discards, keeps and creates.
struct EncryptionResetTests {
    private let account = "alice@localhost"
    private let peer = "bob@localhost"

    private func placeholder(_ digest: String, sender: String? = nil) -> UnreadableMessage {
        UnreadableMessage(accountID: account, chatID: peer, senderID: sender ?? peer, isOutgoing: false,
                          sentAt: Date(timeIntervalSince1970: 1_000), reason: .encryptionReset, key: .ciphertext(sender: sender ?? peer, digest: digest))
    }

    private func photo(_ id: String) -> StoredMessage {
        StoredMessage(id: id, accountID: account, chatID: peer, senderID: account, body: "", sentAt: Date(timeIntervalSince1970: 900), isOutgoing: true,
                      attachment: StoredAttachment(name: "beach.jpg", mediaType: "image/jpeg", size: 1, width: nil, height: nil,
                                                   hash: String(repeating: "0", count: 64), secret: Data([1]), uploadState: .pending))
    }

    @Test func resetRetiresTheOldDeviceDecidesRetainedCiphertextAndWritesTheNewIdentity() async throws {
        try await withEncryptedStore(account: account, chats: [(peer, "Bob"), ("carol@localhost", "Carol")]) { store, url in
            try await store.recordEncryptionDeviceID(accountID: account, deviceID: 111)
            _ = try await store.insertMessage(StoredMessage(id: "kept", accountID: account, chatID: peer, senderID: peer, body: "Hello", isOutgoing: false))
            try await store.retainEncryptedIncoming(accountID: account, sender: peer, digest: "bubble", wire: Data([1]),
                                                    notification: PendingNotificationContext(chatID: peer, sentAt: Date(timeIntervalSince1970: 1_000)))
            try await store.retainEncryptedIncoming(accountID: account, sender: peer, digest: "transport", wire: Data([2]))
            #expect(try await store.enqueueOutgoing(photo("photo")))
            #expect(try await store.enqueueOutgoing(StoredMessage(id: "text", accountID: account, chatID: "carol@localhost", senderID: account, body: "Hi", isOutgoing: true)))
            #expect(try await store.unsendableFileCount(accountID: account) == 1)

            try await store.resetEncryption(EncryptionReset(
                discarded: [.init(accountID: account, revision: 1, placeholders: [placeholder("bubble")], consumed: [CiphertextIdentity(sender: peer, digest: "transport")])],
                replacement: .init(accountID: account, deviceID: 222, data: Data([9]))))

            let state = try #require(await store.encryptionState(accountID: account))
            #expect(state.data == Data([9]) && state.deviceID == 222)
            // Above the discarded row's revision, never a revision the old state was read at.
            #expect(state.revision == 2)
            #expect(try await store.retiredOwnDevices(accountID: account, profile: "legacy") == [111])
            #expect(try await store.retiredOwnDevices(accountID: account, profile: "modern") == [111])
            #expect(try await store.pendingEncryptedIncoming(accountID: account).isEmpty)
            // Both identities are consumed: the ciphertext arriving again (archive, resumed stream) never retains anew.
            #expect(try await store.hasEncryptedIncoming(accountID: account, sender: peer, digest: "bubble"))
            #expect(try await store.hasEncryptedIncoming(accountID: account, sender: peer, digest: "transport"))
            let messages = try await store.messages(accountID: account, chatID: peer)
            #expect(messages.map(\.id).contains("kept"))
            #expect(messages.contains { $0.unreadableReason == .encryptionReset && $0.id == placeholder("bubble").id })
            // The placeholder neither alerts nor counts as unread; the old review candidate went with its row.
            #expect(sqliteRows(url: url, sql: "SELECT COUNT(*) FROM notification_candidates") == [["0"]])
            #expect(sqliteRows(url: url, sql: "SELECT COUNT(*) FROM pending_notification_candidates") == [["0"]])
            #expect(try await store.unreadCounts(accountID: account)[peer] == 1) // "kept" only
            #expect(sqliteRows(url: url, sql: "SELECT message_id,state,rejection FROM outbox ORDER BY sequence")
                    == [["photo", "failed", MessageStore.encryptionResetRejection], ["text", "queued", "NULL"]])
            #expect(try await store.unsendableFileCount(accountID: account) == 0)
        }
    }

    // The failed file's key material is still sealed with the lost key: queued again it could never be sealed and
    // would sit in the outbox for good, so retry refuses it, also when it had failed before. A file failed later can
    // still be retried.
    @Test(arguments: ["queued", "failed"]) func aFileFailedByTheResetCannotBeQueuedAgain(state: String) async throws {
        try await withEncryptedStore(account: account, chats: [(peer, "Bob")]) { store, url in
            #expect(try await store.enqueueOutgoing(photo("photo")))
            #expect(sqliteExecute(url: url, sql: "UPDATE outbox SET state='\(state)'"))
            try await store.resetEncryption(EncryptionReset(discarded: [.init(accountID: account, revision: 1, placeholders: [], consumed: [])], replacement: nil))
            await #expect(throws: MessageStoreError.invalidTransition) { try await store.retryOutgoing(accountID: account, messageID: "photo") }
            #expect(sqliteRows(url: url, sql: "SELECT state,rejection FROM outbox") == [["failed", MessageStore.encryptionResetRejection]])
            #expect(try await store.message(accountID: account, messageID: "photo")?.rejection == MessageStore.encryptionResetRejection)

            #expect(try await store.enqueueOutgoing(photo("other")))
            #expect(sqliteExecute(url: url, sql: "UPDATE outbox SET state='failed' WHERE message_id='other'"))
            try await store.retryOutgoing(accountID: account, messageID: "other")
            #expect(sqliteRows(url: url, sql: "SELECT state FROM outbox WHERE message_id='other'") == [["queued"]])
        }
    }

    @Test func onlyQueuedUpdatesThatNeedTheLostKeysFail() async throws {
        try await withEncryptedStore(account: account, chats: [(peer, "Bob")]) { store, url in
            let text = StoredMessage(id: "text", accountID: account, chatID: peer, senderID: account, body: "Hi", isOutgoing: true)
            for message in [photo("photo"), text] { #expect(try await store.enqueueOutgoing(message)) }
            #expect(sqliteExecute(url: url, sql: "UPDATE messages SET wire_id=id"))
            for target in ["photo", "text"] {
                #expect(try await store.enqueueMessageUpdate(accountID: account, id: "edit-" + target, kind: .correction, chatID: peer,
                                                             targetMessageID: target, body: "Hello"))
            }
            try await store.saveEncryptionState(accountID: account, expectedRevision: 1, data: Data([5]),
                                                control: EncryptionControl(id: "keys", recipient: peer, wire: Data([1])))
            #expect(sqliteExecute(url: url, sql: "UPDATE outbox SET state='serverAccepted'"))

            let discarded = EncryptionReset.Discarded(accountID: account, revision: 2, placeholders: [], consumed: [])
            try await store.resetEncryption(EncryptionReset(discarded: [discarded], replacement: nil))
            #expect(sqliteRows(url: url, sql: "SELECT id,state,rejection FROM outgoing_updates WHERE kind NOT IN ('receipt','marker') ORDER BY id")
                    == [["edit-photo", "failed", MessageStore.encryptionResetRejection], ["edit-text", "queued", "NULL"]])
            // The file shows its old caption again.
            #expect(try await store.eventsForChat(accountID: account, chatID: peer, messageIDs: ["photo", "text"]).keys.sorted() == ["text"])
        }
    }

    // Which updates were made in OMEMO 2 is lost with the state, and legacy OMEMO would send them readable. A group has no
    // readable form.
    @Test func resetSendsNoUpdateOfADirectChat() async throws {
        let room = "room@groups.localhost"
        try await withEncryptedStore(account: account, chats: [(peer, "Bob"), (room, "Group")]) { store, url in
            func reaction(_ id: String, _ chat: String, to target: String, _ wireID: String) -> StoredReactionUpdate {
                StoredReactionUpdate(id: id, accountID: account, chatID: chat, targetMessageID: target, targetWireID: wireID, actorID: account,
                                     reactions: ["👍"], createdAt: Date(timeIntervalSince1970: 1_000))
            }
            for (id, chat, isOwn) in [("theirs", peer, false), ("mine", peer, true), ("edited", peer, true), ("grouped", room, false)] {
                _ = try await store.insertMessage(StoredMessage(id: id, accountID: account, chatID: chat, senderID: isOwn ? account : peer, body: "Hi",
                                                                isOutgoing: isOwn, wireID: id))
            }
            _ = sqliteRows(url: url, sql: "INSERT INTO group_message_references VALUES('\(account)','\(room)','grouped','stanza')")
            try await store.enqueueReaction(reaction("reaction", peer, to: "theirs", "theirs"))
            try await store.enqueueReaction(reaction("group reaction", room, to: "grouped", "stanza"), groupRoom: room)
            try await store.enqueueMessageUpdate(accountID: account, id: "unsend", kind: .retraction, chatID: peer, targetMessageID: "mine")
            try await store.enqueueMessageUpdate(accountID: account, id: "edit", kind: .correction, chatID: peer, targetMessageID: "edited", body: "Hello")
            for kind in [StoredUpdate.Kind.receipt, .marker] {
                #expect(try await store.enqueueReceipt(accountID: account, chatID: peer, targetMessageID: "theirs", kind: kind) != nil)
            }

            try await store.resetEncryption(EncryptionReset(discarded: [.init(accountID: account, revision: 1, placeholders: [], consumed: [])],
                                                            replacement: nil))

            let failed = MessageStore.encryptionResetRejection
            #expect(sqliteRows(url: url, sql: "SELECT id,state,rejection FROM outgoing_updates WHERE kind NOT IN ('receipt','marker') ORDER BY id")
                    == [["edit", "queued", "NULL"], ["group reaction", "queued", "NULL"], ["reaction", "failed", failed], ["unsend", "failed", failed]])
            #expect(try await store.reactions(accountID: account, chatID: peer, messageID: "theirs").isEmpty)
            #expect(try await store.returnedRevisions(accountID: account, chatID: peer) == ["mine": ReturnedRevision(body: nil, rejection: failed)])
            // The chat may be in legacy OMEMO now, so reading it again says nothing about what was read before.
            for kind in [StoredUpdate.Kind.receipt, .marker] {
                #expect(try await store.enqueueReceipt(accountID: account, chatID: peer, targetMessageID: "theirs", kind: kind) == nil)
                #expect(try await store.queuedUpdates(accountID: account, kind: kind).isEmpty)
            }
        }
    }

    @Test func encryptionStateAndWhatItCoversAreSavedTogetherOrNotAtAll() async throws {
        try await withEncryptedStore(account: account, chats: [(peer, "Bob")]) { [account, peer] store, _ in
            _ = try await store.insertMessage(StoredMessage(id: "theirs", accountID: account, chatID: peer, senderID: peer, body: "Hi", isOutgoing: false,
                                                            wireID: "w"))
            func queue(_ target: String) async throws {
                try await store.savingEncryptionState(accountID: account, expectedRevision: 1, data: Data([7])) { store in
                    _ = try store.enqueueReaction(StoredReactionUpdate(id: "r", accountID: account, chatID: peer, targetMessageID: "theirs",
                                                                       targetWireID: target,
                                                                       actorID: account, reactions: ["👍"], createdAt: Date(timeIntervalSince1970: 1_000)))
                }
            }
            await #expect(throws: MessageStoreError.invalidValue) { try await queue("missing") }
            #expect(try await store.encryptionState(accountID: account)?.revision == 1)
            try await queue("w")
            #expect(try await store.encryptionState(accountID: account)?.data == Data([7]))
            #expect(try await store.unsentUpdateNames(accountID: account).map(\.id) == ["r"])
        }
    }

    @Test func resetChangesNothingWhenTheRowMovedOnOrTheNewIDWasUsedBefore() async throws {
        try await withEncryptedStore(account: account, chats: [(peer, "Bob")]) { store, _ in
            try await store.recordEncryptionDeviceID(accountID: account, deviceID: 111)
            try await store.retainEncryptedIncoming(accountID: account, sender: peer, digest: "bubble", wire: Data([1]))
            let before = try await store.encryptionState(accountID: account)
            // Assessed at revision 1, but another write landed since.
            try await store.saveEncryptionState(accountID: account, expectedRevision: 1, data: Data([5]))
            await #expect(throws: MessageStoreError.invalidTransition) {
                try await store.resetEncryption(EncryptionReset(discarded: [.init(accountID: account, revision: 1, placeholders: [placeholder("bubble")], consumed: [])],
                                                                replacement: nil))
            }
            #expect(try await store.encryptionState(accountID: account)?.revision == 2)
            // The new identity may not reuse the discarded device ID: the whole transaction rolls back.
            await #expect(throws: MessageStoreError.invalidTransition) {
                try await store.resetEncryption(EncryptionReset(discarded: [.init(accountID: account, revision: 2, placeholders: [placeholder("bubble")], consumed: [])],
                                                                replacement: .init(accountID: account, deviceID: 111, data: Data([9]))))
            }
            let after = try #require(await store.encryptionState(accountID: account))
            #expect(after.revision == 2 && after.data == Data([5]) && after.deviceID == before?.deviceID)
            #expect(try await store.retiredOwnDevices(accountID: account).isEmpty)
            #expect(try await store.pendingEncryptedIncoming(accountID: account).count == 1)
            // A retained row left undecided would stay undecryptable forever: refused.
            await #expect(throws: MessageStoreError.invalidTransition) {
                try await store.resetEncryption(EncryptionReset(discarded: [.init(accountID: account, revision: 2, placeholders: [], consumed: [])], replacement: nil))
            }
            #expect(try await store.encryptionState(accountID: account) != nil)
        }
    }

    @Test func resetNeedsTheLeaseAndOnlyTouchesTheAccountsItNames() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MessageStore(url: directory.appending(path: "messages.sqlite"))
        try await store.saveEncryptionState(accountID: account, expectedRevision: nil, data: Data([0]))
        try await store.saveEncryptionState(accountID: "other@localhost", expectedRevision: nil, data: Data([7]))
        try await store.recordEncryptionDeviceID(accountID: "other@localhost", deviceID: 333)
        let reset = EncryptionReset(discarded: [.init(accountID: account, revision: 1, placeholders: [], consumed: [])], replacement: nil)
        await #expect(throws: MessageStoreError.transportOwnershipRequired) { try await store.resetEncryption(reset) }
        try await store.acquireTransportOwnership()
        try await store.resetEncryption(reset)
        #expect(try await store.encryptionState(accountID: account) == nil)
        // A row without a recorded device ID retires nothing; the other account keeps its state and ID.
        #expect(try await store.retiredOwnDevices(accountID: account).isEmpty)
        #expect(try await store.encryptionState(accountID: "other@localhost") == EncryptionState(revision: 1, data: Data([7]), deviceID: 333))
        #expect(try await store.retiredOwnDevices(accountID: "other@localhost").isEmpty)
        try await store.close()
    }

    @Test func aRecordedDeviceIDIsNeverRelabelled() async throws {
        try await withEncryptedStore(account: account) { store, _ in
            try await store.recordEncryptionDeviceID(accountID: account, deviceID: 111)
            try await store.recordEncryptionDeviceID(accountID: account, deviceID: 111)
            await #expect(throws: MessageStoreError.conflictingIdentity) { try await store.recordEncryptionDeviceID(accountID: account, deviceID: 112) }
            #expect(try await store.encryptionState(accountID: account)?.deviceID == 111)
            // A later save of the state keeps the recorded ID.
            try await store.saveEncryptionState(accountID: account, expectedRevision: 1, data: Data([4]))
            #expect(try await store.encryptionState(accountID: account)?.deviceID == 111)

            try await store.resetEncryption(EncryptionReset(discarded: [.init(accountID: account, revision: 2, placeholders: [], consumed: [])], replacement: nil))
            #expect(try await store.retiredOwnDevices(accountID: account) == [111])
        }
    }
}
