import Foundation
import Testing
@testable import MessageStore

private let account = "me@example.org"
private let stranger = "stranger@example.org"

private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

private func deliver(_ store: MessageStore, _ id: String, at seconds: TimeInterval, outgoing: Bool = false, queuesReceipt: Bool = false) async throws {
    let revision = try #require(try await store.encryptionStateRevision(accountID: account))
    let sender = outgoing ? account : stranger
    let message = StoredMessage(id: id, accountID: account, chatID: stranger, senderID: sender, body: "Hello", sentAt: at(seconds), isOutgoing: outgoing,
                                encryptionProfile: "modern", wireID: id, wireIDAuthenticated: true)
    try await store.commitEncryptedIncoming(accountID: account, sender: sender, digest: id, expectedRevision: revision, state: Data([1]),
                                            message: message, queuesReceipt: queuesReceipt)
}

private func retain(_ store: MessageStore, _ digest: String, at seconds: TimeInterval) async throws {
    try await store.retainEncryptedIncoming(accountID: account, sender: stranger, digest: digest, wire: Data([1]),
                                            notification: PendingNotificationContext(chatID: stranger, sentAt: at(seconds)))
}

struct MessageRequestTests {
    @Test func onlyAChatSomeoneElseStartedIsARequest() async throws {
        try await withEncryptedStore(account: account) { store, _ in
            try await store.createChatIfMissing(accountID: account, chatID: stranger, title: stranger)
            try await deliver(store, "reply", at: 1)
            #expect(try await store.messageRequests(accountID: account).isEmpty, "the user started this chat")
        }
        for retained in [false, true] {
            try await withEncryptedStore(account: account) { store, _ in
                if retained { try await retain(store, "first", at: 1) } else { try await deliver(store, "first", at: 1) }
                #expect(try await store.chats(accountID: account).map(\.request) == [.pending])
            }
        }
    }

    @Test func writingStartingOrAcceptingTakesTheChatUpForGood() async throws {
        let steps: [(String, (MessageStore) async throws -> Void)] = [
            ("sent from another device", { try await deliver($0, "own", at: 2, outgoing: true) }),
            ("sent here", {
                try await $0.enqueueOutgoing(StoredMessage(id: "own", accountID: account, chatID: stranger, senderID: account, body: "Hi", isOutgoing: true))
            }),
            ("started", { try await $0.createChatIfMissing(accountID: account, chatID: stranger, title: stranger) }),
            ("accepted", { try await $0.acceptRequests(accountID: account, chatIDs: [stranger]) }),
        ]
        for (name, step) in steps {
            try await withEncryptedStore(account: account) { store, _ in
                try await deliver(store, "first", at: 1)
                try await step(store)
                try await deliver(store, "second", at: 3)
                #expect(try await store.messageRequests(accountID: account).isEmpty, "\(name)")
            }
        }
    }

    @Test func receiptsWaitForAcceptance() async throws {
        try await withEncryptedStore(account: account) { store, _ in
            try await deliver(store, "first", at: 1, queuesReceipt: true)
            _ = try await store.enqueueReceipt(accountID: account, chatID: stranger, targetMessageID: "first", kind: .marker)
            #expect(try await store.queuedReceipts(accountID: account).isEmpty)
            try await store.acceptRequests(accountID: account, chatIDs: [stranger])
            #expect(try await store.queuedReceipts(accountID: account).map(\.kind) == [.receipt, .marker])
        }
    }

    @Test func decliningLastsUntilTheSenderWritesAgain() async throws {
        for retained in [false, true] {
            try await withEncryptedStore(account: account) { store, _ in
                try await deliver(store, "first", at: 1)
                let first = try await store.pendingNotifications(accountID: account)
                #expect(first.candidates.map(\.isRequest) == [true])
                // The clock is ahead of the server's times, and the decline still ends with the next message.
                try await store.declineRequest(accountID: account, chatID: stranger, at: at(10))
                try await deliver(store, "history", at: 0.5)
                #expect(try await store.messageRequests(accountID: account) == [stranger: .declined], "older history leaves it declined")
                #expect(try await store.pendingNotifications(accountID: account).candidates.isEmpty)
                if retained { try await retain(store, "again", at: 2) } else { try await deliver(store, "again", at: 2) }
                #expect(try await store.messageRequests(accountID: account) == [stranger: .pending])
                #expect(try await store.pendingNotifications(accountID: account).candidates.map(\.isRequest) == [true])
            }
        }
    }

    // v29: a chat from before is a request only when nothing in it came from the user.
    @Test func upgradingKeepsChatsTheUserWroteInAndGroups() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "requests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        let old = try MessageStore(url: url)
        let messages: [(chat: String, sender: String)] = [(stranger, stranger), ("friend@example.org", "friend@example.org"), ("friend@example.org", account),
                                                          ("room@rooms.example.org", stranger)]
        for chat in Set(messages.map(\.chat)).union(["empty@example.org"]) { try await old.upsertChat(accountID: account, chatID: chat, title: chat) }
        for (index, message) in messages.enumerated() {
            try await old.insertMessage(StoredMessage(id: "\(index)", accountID: account, chatID: message.chat, senderID: message.sender, body: "Hi",
                                                      isOutgoing: message.sender == account))
        }
        try await old.close()
        #expect(sqliteExecute(url: url, sql: "ALTER TABLE chats DROP COLUMN request; PRAGMA user_version=27"))

        let store = try MessageStore(url: url)
        #expect(try await store.messageRequests(accountID: account) == [stranger: .pending])
        try await store.close()
    }
}
