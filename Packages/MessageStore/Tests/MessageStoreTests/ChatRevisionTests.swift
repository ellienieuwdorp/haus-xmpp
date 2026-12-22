import Foundation
import Testing
@testable import MessageStore

private let account = "synthetic@example.org", peer = "peer@example.org", other = "other@example.org"

private func message(_ id: String, at seconds: TimeInterval, in chat: String = peer, account owner: String = account, outgoing: Bool = false,
                     attachment: StoredAttachment? = nil, preview: StoredLinkPreview? = nil) -> StoredMessage {
    StoredMessage(id: id, accountID: owner, chatID: chat, senderID: outgoing ? owner : chat, body: id, sentAt: Date(timeIntervalSince1970: seconds),
                  isOutgoing: outgoing, wireID: id, attachment: attachment, linkPreview: preview)
}

private func page(_ store: MessageStore, _ chat: String) async throws -> OpenChatPage {
    try await store.openChatPage(accountID: account, chatID: chat, boundary: nil) { _, _ in .newest(limit: 100) }
}

@Test func aPageIsOutOfDateOnceAnythingItShowsChanges() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer"), (other, "Other")]) { store, url in
        try await store.insertMessage(message("first", at: 1, outgoing: true))
        try await store.insertMessage(message("second", at: 2, in: other))
        let elsewhere = try await page(store, other)
        let receipt = MessageEvent(id: "receipt", chatID: peer, actorID: peer, targetWireID: "first", kind: .displayed, payload: "{}",
                                   updatedAt: Date(timeIntervalSince1970: 3))
        let changes: [(String, @Sendable () async throws -> Void)] = [
            ("a late message", { try await store.insertMessage(message("late", at: 0)) }),
            ("a star", { try await store.setStarred(accountID: account, messageID: "first", starred: true) }),
            ("reading it", { try await store.markRead(accountID: account, chatID: peer, throughMessageID: "late") }),
            ("a receipt", { try await store.recordReceipt(accountID: account, event: receipt) }),
            ("a message to send", { try await store.enqueueOutgoing(message("sent", at: 4, outgoing: true)) }),
            ("its sending", { _ = try await store.claimNextOutgoing(accountID: account) }),
        ]
        for (name, change) in changes {
            let read = try await page(store, peer)
            #expect(store.chatRevision(accountID: account, chatID: peer) == read.revision, "\(name)")
            try await change()
            #expect(store.chatRevision(accountID: account, chatID: peer) != read.revision, "\(name)")
        }
        #expect(store.chatRevision(accountID: account, chatID: other) == elsewhere.revision)

        // Another process's write, known once the chat list is read again.
        #expect(sqliteExecute(url: url, sql: "UPDATE messages SET starred=1"))
        _ = try await store.chats(accountID: account)
        #expect(store.chatRevision(accountID: account, chatID: other) != elsewhere.revision)
    }
}

@Test func aMessagesFileAndPreviewAreItsOwnAccounts() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer")]) { store, _ in
        try await store.upsertChat(accountID: other, chatID: peer, title: "Peer")
        let file = StoredAttachment(name: "a", mediaType: "application/pdf", size: 1, hash: String(repeating: "0", count: 64), secret: Data([0]))
        let preview = StoredLinkPreview(url: "https://example.org", title: "Title", summary: nil, imageData: nil, imageType: nil,
                                        imageAlt: nil, source: .sender)
        let stored = [message("plain", at: 1), message("file", at: 2, attachment: file), message("link", at: 3, preview: preview)]
        for message in stored { try await store.insertMessage(message) }
        for id in ["plain", "file", "link"] { try await store.insertMessage(message(id, at: 4, account: other, attachment: id == "plain" ? file : nil)) }
        #expect(try await store.messages(accountID: account, chatID: peer) == stored)
    }
}
