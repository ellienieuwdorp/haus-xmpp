import Foundation
import Testing
@testable import MessageStore

private let account = "self@x"
private let peer = "peer@x"
private func time(_ minutes: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + minutes * 60) }

private func deliver(_ store: MessageStore, _ id: String, at minutes: Double) async throws {
    let revision = try #require(try await store.encryptionStateRevision(accountID: account))
    var message = StoredMessage(id: id, accountID: account, chatID: peer, senderID: peer, body: "Synthetic", sentAt: time(minutes),
                                encryptionProfile: "modern", wireID: id)
    message.timeSource = .delivery
    try await store.commitEncryptedIncoming(accountID: account, sender: peer, digest: id, expectedRevision: revision, state: Data([1]),
                                            message: message, archiveStanzaID: "archive-" + id)
}

private func correct(_ store: MessageStore, _ id: String, to minutes: Double, copy: String? = nil) async throws {
    try await store.correctTime(accountID: account, sender: peer, digest: id, stanzaID: copy ?? "archive-" + id, archivedAt: time(minutes))
}

@Test func theArchiveCorrectsDeliveryTimesWithoutChangingWhatIsRead() async throws {
    try await withEncryptedStore(account: account) { store, _ in
        for (id, minutes) in [("read", 10.0), ("pointer", 20), ("early", 30), ("unread", 40)] { try await deliver(store, id, at: minutes) }
        #expect(try await store.markRead(accountID: account, chatID: peer, throughMessageID: "pointer"))
        let pointer = try await store.readPointer(accountID: account, chatID: peer)
        let alerts = try await store.pendingNotificationMessageIDs(accountID: account)

        try await correct(store, "unread", to: 50) // the archive's first page is not committed yet
        try await store.recordEmptyArchive(accountID: account, archiveID: account)
        try await correct(store, "pointer", to: 5)
        try await correct(store, "read", to: 25)   // would become unread
        try await correct(store, "early", to: 15)  // would become read
        try await correct(store, "unread", to: 35, copy: "replay")
        try await correct(store, "unread", to: 39.5)
        try await correct(store, "unread", to: 50)
        try await correct(store, "unread", to: 60) // corrected once

        let messages = try await store.messages(accountID: account, chatID: peer)
        #expect(messages.map(\.id) == ["pointer", "read", "early", "unread"])
        #expect(messages.map { ($0.sentAt.timeIntervalSince(time(0)) / 60).rounded() } == [5, 20, 20, 50])
        #expect(try await store.unreadMessages(accountID: account, chatID: peer) == UnreadMessages(count: 2, firstMessageID: "early", badgeCount: 2))
        #expect(try await store.readPointer(accountID: account, chatID: peer) == pointer)
        #expect(try await store.pendingNotificationMessageIDs(accountID: account) == alerts)
    }
}

@Test func aVersion29StoreKeepsTheTimesItHas() async throws {
    try await withEncryptedStore(account: account) { store, url in
        try await deliver(store, "old", at: 10)
        try await store.close()
        #expect(sqliteExecute(url: url, sql: "ALTER TABLE messages DROP COLUMN time_source; PRAGMA user_version=29"))
        let upgraded = try MessageStore(url: url)
        try await correct(upgraded, "old", to: 5)
        let message = try #require(try await upgraded.message(accountID: account, messageID: "old"))
        #expect(message.sentAt == time(10) && message.timeSource == nil)
        try await deliver(upgraded, "new", at: 20)
        #expect(try await upgraded.message(accountID: account, messageID: "new")?.timeSource == .delivery)
        try await upgraded.close()
    }
}
