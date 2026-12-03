import Foundation
import Testing
@testable import MessageStore

@Suite struct DraftTests {
    private func withDatabase(_ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "drafts-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory.appending(path: "messages.sqlite"))
    }

    // Also what a restored pre-upgrade backup goes through.
    @Test func aReleasedStoreGainsDraftsAndKeepsThem() async throws {
        try await withDatabase { url in
            try writePreviousReleaseStore(at: url, schema: 27)
            var account = "", chat = ""
            for opening in 0..<2 {
                let store = try MessageStore(url: url)
                account = try #require(try await store.storedAccountIDs().sorted().first)
                chat = try #require(try await store.chats(accountID: account).first).id
                #expect(try await store.drafts(accountID: account) == (opening == 0 ? [:] : [chat: "See you"]))
                try await store.saveDraft(accountID: account, chatID: chat, text: "See you")
                try await store.close()
            }
        }
    }

    @Test func savingTheMessageRemovesItsDraftAndNoOther() async throws {
        try await withDatabase { url in
            let store = try MessageStore(url: url)
            for (account, chat) in [("a", "bob"), ("a", "room"), ("b", "bob")] {
                try await store.upsertChat(accountID: account, chatID: chat, title: chat)
                try await store.saveDraft(accountID: account, chatID: chat, text: "Hi")
            }
            func message(_ id: String) -> StoredMessage {
                StoredMessage(id: id, accountID: "a", chatID: "bob", senderID: "a", body: "Hi", isOutgoing: true)
            }
            // Sent from the share sheet or a notification, not from the composer.
            try await store.enqueueOutgoing(message("elsewhere"))
            #expect(try await store.drafts(accountID: "a") == ["bob": "Hi", "room": "Hi"])
            try await store.enqueueOutgoing(message("composer"), clearsDraft: true)
            #expect(try await store.drafts(accountID: "a") == ["room": "Hi"])
            #expect(try await store.drafts(accountID: "b") == ["bob": "Hi"])
            // A write landing after the account was erased brings nothing back.
            try await store.saveDraft(accountID: "gone", chatID: "bob", text: "Hi")
            #expect(try await store.storedAccountIDs() == ["a", "b"])
            try await store.close()
        }
    }
}
