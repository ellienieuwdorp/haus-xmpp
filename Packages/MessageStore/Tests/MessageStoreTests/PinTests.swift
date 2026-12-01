import Foundation
import Testing
@testable import MessageStore

// A fresh store in its own temporary directory holding `chats` for each account; closed and removed afterwards.
private func withStore(_ chats: [String: [String]], _ operation: (MessageStore, URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "pins-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "messages.sqlite")
    let store = try MessageStore(url: url)
    do {
        for (account, ids) in chats {
            for id in ids { try await store.upsertChat(accountID: account, chatID: id, title: id) }
        }
        try await operation(store, url)
        try await store.close()
    } catch { try? await store.close(); throw error }
}

private func pinOrders(_ store: MessageStore, _ account: String) async throws -> [String: Int] {
    Dictionary(uniqueKeysWithValues: try await store.chats(accountID: account).compactMap { chat in chat.pinOrder.map { (chat.id, $0) } })
}

struct PinTests {
    @Test func pinsAppendUpToTheLimit() async throws {
        let ids = (0...PinLimit.max).map { "c\($0)" }
        try await withStore(["a": ids]) { store, _ in
            for (position, id) in ids.prefix(PinLimit.max).enumerated() {
                #expect(try await store.pin(accountID: "a", chatID: id) == .pinned(position))
            }
            #expect(try await store.pin(accountID: "a", chatID: "c0") == .alreadyPinned)
            #expect(try await store.pin(accountID: "a", chatID: ids[PinLimit.max]) == .limitReached)
            #expect(try await store.pinnedChatIDs(accountID: "a") == Array(ids.prefix(PinLimit.max)))
            await #expect(throws: MessageStoreError.invalidValue) { try await store.pin(accountID: "a", chatID: "unknown") }
            // The list leads with the pins in pin order, whatever their recency.
            try await store.insertMessage(StoredMessage(id: "m", accountID: "a", chatID: "c8", senderID: "c8", body: "Newest"))
            #expect(try await store.chats(accountID: "a").map(\.id) == ids)
        }
    }

    @Test func unpinningClosesTheGap() async throws {
        try await withStore(["a": ["w", "x", "y", "z"]]) { store, _ in
            for id in ["w", "x", "y"] { _ = try await store.pin(accountID: "a", chatID: id) }
            try await store.unpin(accountID: "a", chatID: "x")
            try await store.unpin(accountID: "a", chatID: "z")
            #expect(try await pinOrders(store, "a") == ["w": 0, "y": 1])
            #expect(try await store.pin(accountID: "a", chatID: "z") == .pinned(2))
            #expect(try await store.pinnedChatIDs(accountID: "a") == ["w", "y", "z"])
        }
    }

    @Test func reorderingTakesOnlyAPermutationOfThePins() async throws {
        try await withStore(["a": ["x", "y", "z", "free"]]) { store, _ in
            for id in ["x", "y", "z"] { _ = try await store.pin(accountID: "a", chatID: id) }
            for wrong in [["x", "y"], ["x", "y", "z", "free"], ["x", "y", "free"], ["x", "x", "y"], []] {
                await #expect(throws: MessageStoreError.invalidValue) { try await store.setPinOrder(accountID: "a", orderedChatIDs: wrong) }
            }
            #expect(try await store.pinnedChatIDs(accountID: "a") == ["x", "y", "z"])
            try await store.setPinOrder(accountID: "a", orderedChatIDs: ["z", "x", "y"])
            #expect(try await pinOrders(store, "a") == ["z": 0, "x": 1, "y": 2])
        }
    }

    // The same chat IDs under two accounts: each account's pins, count and order are its own.
    @Test func pinsBelongToOneAccount() async throws {
        let ids = (0..<PinLimit.max).map { "c\($0)" }
        try await withStore(["a": ids, "b": ids]) { store, _ in
            for id in ids { _ = try await store.pin(accountID: "b", chatID: id) }
            #expect(try await store.pin(accountID: "a", chatID: "c1") == .pinned(0))
            #expect(try await store.pin(accountID: "a", chatID: "c0") == .pinned(1))
            try await store.setPinOrder(accountID: "a", orderedChatIDs: ["c0", "c1"])
            try await store.unpin(accountID: "a", chatID: "c0")
            #expect(try await store.pinnedChatIDs(accountID: "a") == ["c1"])
            #expect(try await store.pinnedChatIDs(accountID: "b") == ids)
            await #expect(throws: MessageStoreError.invalidValue) { try await store.setPinOrder(accountID: "b", orderedChatIDs: ["c1"]) }
        }
    }

    // A schema-27 store (the real fixture plus ten message-less chats, all flagged): the pins keep the order the list
    // showed (newest message first, message-less by address) and stop at the limit; the flag column goes.
    @Test func pinnedFlagsBecomeOrdersInListOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "pins-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        try writePreviousReleaseStore(at: url, schema: 27)
        let extra = (0..<10).map { "('ellie@example.org','c\($0)@example.org','C\($0)',1)" }.joined(separator: ",")
        #expect(sqliteExecute(url: url, sql: "UPDATE chats SET pinned=1; INSERT INTO chats(account_id,id,title,pinned) VALUES \(extra);"))

        for _ in 0..<2 {
            let store = try MessageStore(url: url)
            let pinned = try await store.pinnedChatIDs(accountID: "ellie@example.org")
            #expect(pinned == ["team@rooms.example.org", "bob@example.org"] + (0..<7).map { "c\($0)@example.org" })
            #expect(try await store.chats(accountID: "ellie@example.org").filter(\.isPinned).map(\.id) == pinned)
            try await store.close()
        }
        #expect(sqliteRows(url: url, sql: "SELECT COUNT(*) FROM pragma_table_info('chats') WHERE name='pinned'") == [["0"]])
        #expect(sqliteRows(url: url, sql: "PRAGMA user_version") == [["\(MessageStore.currentSchemaVersion)"]])
    }

    // A schema-21 store whose only chat, under the typed account spelling, is flagged: the address rewrite runs on the
    // flag, then the flag becomes the first pin of the normal spelling.
    @Test func aFlaggedChatSurvivesTheAddressRewrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "pins-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        try writePreviousReleaseStore(at: url, schema: 21)
        #expect(sqliteExecute(url: url, sql: "UPDATE chats SET pinned=1;"))
        let store = try MessageStore(url: url)
        #expect(try await store.pinnedChatIDs(accountID: "ellie@example.org") == ["bob@example.org"])
        try await store.close()
    }

    // Two spellings of one account, each with pins, reach the address rewrite (as after a rolled-back one): a chat
    // pinned under both takes the earlier place, the typed spelling's other pin joins, and the orders close up.
    @Test func addressMergeKeepsTheEarlierPlaceAndClosesTheOrders() async throws {
        let typed = "Ellie@Example.org", account = "ellie@example.org"
        try await withStore([account: ["dave@example.org", "bob@example.org"], typed: ["Bob@Example.org", "erin@example.org"]]) { store, url in
            for id in ["dave@example.org", "bob@example.org"] { _ = try await store.pin(accountID: account, chatID: id) }
            for id in ["Bob@Example.org", "erin@example.org"] { _ = try await store.pin(accountID: typed, chatID: id) }
            try await store.close()
            #expect(sqliteExecute(url: url, sql: "PRAGMA user_version=22"))

            let reopened = try MessageStore(url: url)
            #expect(try await reopened.pinnedChatIDs(accountID: typed).isEmpty)
            #expect(try await pinOrders(reopened, account) == ["bob@example.org": 0, "dave@example.org": 1, "erin@example.org": 2])
            try await reopened.close()
        }
    }
}
