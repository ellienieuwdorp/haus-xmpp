import Foundation
import MessageStore
import Testing
@testable import MessagingCore

@MainActor @Suite struct ChatDraftsTests {
    private func withStore(_ body: (MessageStore) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "chat-drafts-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MessageStore(url: directory.appending(path: "messages.sqlite"))
        for account in ["a", "b"] { try await store.upsertChat(accountID: account, chatID: "bob", title: "Bob") }
        try await body(store)
        try await store.close()
    }

    @Test func typingIsSavedOnceASecondAndComesBackAfterARelaunch() async throws {
        try await withStore { store in
            let clock = TestClock(), drafts = ChatDrafts(clock: clock)
            try await drafts.load(from: store, account: "a")
            let draft = drafts.draft(account: "a", chat: "bob")
            for text in ["S", "Se", "See"] { draft.update(text) }
            try await clock.sleepers(1)
            #expect(clock.sleeperCount == 1, "a keystroke starts no save of its own")
            #expect(try await store.drafts(accountID: "a") == [:])
            clock.advance(by: ChatDrafts.interval)
            try await eventually("the draft to be saved") { (try? await store.drafts(accountID: "a")) == ["bob": "See"] }
            draft.update("See you")
            await drafts.save().value
            #expect(try await store.drafts(accountID: "a") == ["bob": "See you"])

            let relaunched = ChatDrafts(clock: clock)
            try await relaunched.load(from: store, account: "a")
            #expect(relaunched.revision == 1)
            #expect(relaunched.draft(account: "a", chat: "bob").text == "See you")
            #expect(relaunched.draft(account: "b", chat: "bob").text.isEmpty)
            draft.update(" \n")
            await drafts.save().value
            #expect(try await store.drafts(accountID: "a") == [:], "blank text is no draft")
        }
    }

    // The process may end at any point of a send: the text is the draft until the message is stored, then never again.
    @Test func aSentTextIsTheDraftUntilItsMessageIsStored() async throws {
        try await withStore { store in
            let drafts = ChatDrafts(clock: TestClock())
            try await drafts.load(from: store, account: "a")
            let draft = drafts.draft(account: "a", chat: "bob")
            draft.update("See you")
            let taken = draft.take("See you")
            draft.update("")
            await taken.value
            await drafts.save().value
            #expect(try await store.drafts(accountID: "a") == ["bob": "See you"])
            let message = StoredMessage(id: "m", accountID: "a", chatID: "bob", senderID: "a", body: "See you", isOutgoing: true)
            try await store.enqueueOutgoing(message, clearsDraft: true)
            draft.update("And")
            await drafts.save().value
            #expect(try await store.drafts(accountID: "a") == [:])
            draft.sent()
            draft.returned()
            await drafts.save().value
            #expect(try await store.drafts(accountID: "a") == ["bob": "And"])
        }
    }

    @Test func aFailedSendGivesTheTextBackUnlessMoreWasTyped() async throws {
        try await withStore { store in
            let drafts = ChatDrafts(clock: TestClock())
            try await drafts.load(from: store, account: "a")
            let draft = drafts.draft(account: "a", chat: "bob")
            for (typed, kept) in [("", "See you"), ("And", "And")] {
                _ = draft.take("See you")
                draft.update(typed)
                // Another account may be selected by the time the send ends.
                try await drafts.load(from: store, account: "b")
                draft.returned()
                #expect(draft.text == kept)
                await drafts.save().value
                #expect(try await store.drafts(accountID: "a") == ["bob": kept])
                try await drafts.load(from: store, account: "a")
            }
            #expect(try await store.drafts(accountID: "b") == [:])
        }
    }

    // A restored backup or transfer replaces the store: its drafts win over what the old one held, except text typed since
    // the last save.
    @Test func anotherStoreBringsItsOwnDrafts() async throws {
        try await withStore { old in
            try await withStore { restored in
                try await restored.upsertChat(accountID: "a", chatID: "room", title: "Room")
                try await restored.saveDraft(accountID: "a", chatID: "bob", text: "Restored")
                let drafts = ChatDrafts(clock: TestClock())
                try await drafts.load(from: old, account: "a")
                let bob = drafts.draft(account: "a", chat: "bob"), room = drafts.draft(account: "a", chat: "room")
                bob.update("Old")
                await drafts.save().value
                room.update("Just typed")
                try await drafts.load(from: restored, account: "a")
                #expect(bob.text == "Restored")
                await drafts.save().value
                #expect(try await restored.drafts(accountID: "a") == ["bob": "Restored", "room": "Just typed"])
            }
        }
    }
}
