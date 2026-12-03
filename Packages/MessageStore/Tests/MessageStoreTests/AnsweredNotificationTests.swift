import Foundation
import Testing
@testable import MessageStore

// An own message another client sent clears the chat's older notifications and leaves the read pointer alone.

private let account = "me@example.org"
private let peer = "peer@example.org"
private let other = "other@example.org"
private let room = "room@rooms.example.org"

private func date(_ second: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + second) }

private func message(_ id: String, chat: String = peer, sender: String = peer, at second: Double) -> StoredMessage {
    StoredMessage(id: id, accountID: account, chatID: chat, senderID: sender, body: "Synthetic", sentAt: date(second),
                  isOutgoing: sender == account, encryptionProfile: "modern", wireID: id, wireIDAuthenticated: chat != room)
}

private func commit(_ store: MessageStore, _ message: StoredMessage) async throws {
    let revision = try #require(try await store.encryptionStateRevision(accountID: account))
    try await store.commitEncryptedIncoming(accountID: account, sender: message.senderID, digest: message.id, expectedRevision: revision,
                                            state: Data([UInt8(revision % 250)]), message: message, groupRoom: message.chatID == room ? room : nil)
}

private func waiting(_ store: MessageStore) async throws -> Set<NotificationCandidateKey> {
    Set(try await store.pendingNotifications(accountID: account).candidates.map(\.key))
}

@Test(arguments: [peer, room])
func aReplyFromAnotherClientClearsOnlyWhatItAnswers(chat: String) async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer"), (room, "Book club"), (other, "Other")]) { store, _ in
        try await commit(store, message("before", chat: chat, at: 10))
        try await commit(store, message("elsewhere", chat: other, sender: other, at: 10))
        // Out of order: a message sent after the reply is stored before it, and a delayed one that looks older after it.
        try await commit(store, message("after", chat: chat, at: 30))
        try await commit(store, message("reply", chat: chat, sender: account, at: 20))
        try await commit(store, message("delayed", chat: chat, at: 15))
        // An old own message that catch-up brings in last clears nothing newer.
        try await commit(store, message("old", chat: chat, sender: account, at: 1))
        #expect(try await waiting(store) == [.message("elsewhere"), .message("after"), .message("delayed")])
        let delivered: Set = ["before", "elsewhere", "after", "delayed"]
        #expect(try await store.answeredNotificationMessageIDs(accountID: account, messageIDs: delivered) == ["before"])
        #expect(try await store.readPointer(accountID: account, chatID: chat) == nil)
        #expect(try await store.unreadCounts(accountID: account)[chat] == 3)
    }
}

@Test func onlyAnAuthenticatedMessageAnotherClientSentAnswers() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer")]) { store, _ in
        try await commit(store, message("before", at: 10))
        try await store.enqueueOutgoing(message("sent-from-here", sender: account, at: 20))
        try await store.recordUnreadableMessage(UnreadableMessage(accountID: account, chatID: peer, senderID: account, isOutgoing: true,
            sentAt: date(20), reason: .decryptFailed, key: .ciphertext(sender: account, digest: "unreadable")))
        #expect(try await waiting(store) == [.message("before")])
        #expect(try await store.answeredNotificationMessageIDs(accountID: account, messageIDs: ["before"]).isEmpty)
    }
}

@Test func aReplyFromAnotherClientEndsOlderReactionNotifications() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer")]) { store, _ in
        func react(to target: String, at second: Double) async throws {
            let revision = try #require(try await store.encryptionStateRevision(accountID: account))
            let reaction = AuthenticatedReaction(id: "r-" + target, chatID: peer, actorID: peer, targetWireID: target, reactions: ["👍"],
                                                 updatedAt: date(second))
            try await store.commitEncryptedIncoming(accountID: account, sender: peer, digest: reaction.id, expectedRevision: revision,
                                                    state: Data([9]), message: nil, reaction: reaction)
        }
        for id in ["posted", "newer", "waiting"] { try await store.insertMessage(message(id, sender: account, at: 0)) }
        try await react(to: "posted", at: 10)
        try await react(to: "newer", at: 30)
        try await store.removeNotificationCandidates(accountID: account, keys: store.pendingNotifications(accountID: account).claimed)
        try await react(to: "waiting", at: 12)
        try await commit(store, message("reply", sender: account, at: 20))
        #expect(try await store.pendingReactionCandidates(accountID: account).isEmpty)
        let live = try await store.liveReactionNotifications(accountID: account, targetMessageIDs: ["posted", "newer", "waiting"])
        #expect(live.map(\.targetMessageID) == ["newer"])
    }
}
