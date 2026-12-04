import CSQLite
import Foundation
import os

// Counts the writes to a chat's messages and read pointer, so a page read earlier can be checked without reading it again.
final class ChatRevisions: Sendable {
    private struct Chat: Hashable { let account: String, id: String }
    private struct State { var all = 0, chats: [Chat: Int] = [:] }
    private let state = OSAllocatedUnfairLock(initialState: State())
    // Shared, so a page read from a store since replaced never looks current in its successor.
    private static let last = OSAllocatedUnfairLock(initialState: 0)
    private static func next() -> Int { last.withLock { $0 += 1; return $0 } }

    func changed(account: String, chat: String) {
        state.withLock { $0.chats[Chat(account: account, id: chat)] = Self.next() }
    }

    func changedAll() {
        state.withLock { $0.all = Self.next(); $0.chats = [:] }
    }

    func revision(account: String, chat: String) -> Int {
        state.withLock { max($0.all, $0.chats[Chat(account: account, id: chat)] ?? 0) }
    }
}

extension MessageStore {
    /// Equal to `OpenChatPage.revision` while this chat's messages and what is unread have not changed since. Another
    /// process's writes count once the chat list or a page is read again.
    public nonisolated func chatRevision(accountID: String, chatID: String) -> Int {
        revisions.revision(account: accountID, chat: chatID)
    }

    // Every chat counts as changed after another connection wrote, and on a new connection of our own.
    func noteOtherWriters() throws {
        let connection = try connection
        let version = try connection.query("PRAGMA data_version").first?[0].integer
        guard connection.otherWrites != version else { return }
        connection.otherWrites = version
        revisions.changedAll()
    }

    func trackChatChanges() throws { try connection.trackChatChanges(revisions) }
}

extension Connection {
    // Temporary triggers see every statement's rows on this connection, cascades included, and leave the file as it is.
    func trackChatChanges(_ revisions: ChatRevisions) throws {
        guard !tracksChatChanges else { return }
        guard let handle else { throw MessageStoreError.closed }
        let result = sqlite3_create_function_v2(handle, "chat_changed", 2, SQLITE_UTF8, Unmanaged.passRetained(revisions).toOpaque(), { context, _, arguments in
            guard let revisions = sqlite3_user_data(context), let account = arguments?[0].flatMap(sqlite3_value_text),
                  let chat = arguments?[1].flatMap(sqlite3_value_text) else { return }
            Unmanaged<ChatRevisions>.fromOpaque(revisions).takeUnretainedValue().changed(account: String(cString: account), chat: String(cString: chat))
        }, nil, nil, { $0.map { Unmanaged<ChatRevisions>.fromOpaque($0).release() } })
        guard result == SQLITE_OK else { throw error(result) }
        let ofMessage = "(SELECT chat_id FROM main.messages WHERE account_id=row.account_id AND id=row.message_id)"
        // Publishing a read pointer leaves `read_sent_at` alone. A baseline of the account's archive covers every chat.
        let tables = [("messages", "", "row.chat_id"), ("message_events", "", "row.chat_id"), ("group_message_references", "", "row.room"),
                      ("outbox", "", ofMessage), ("attachments", "", ofMessage), ("message_link_previews", "", ofMessage),
                      ("outgoing_updates", "", "row.chat_id"), ("chat_read_state", " OF read_sent_at", "row.chat_id"),
                      ("read_baselines", "", "id) FROM main.chats WHERE account_id=row.account_id AND row.archive_id IN (id,row.account_id")]
        for (table, columns, chat) in tables {
            for (change, row) in [("INSERT", "NEW."), ("UPDATE", "NEW."), ("DELETE", "OLD.")] {
                try execute("""
                    CREATE TEMP TRIGGER IF NOT EXISTS \(table)_\(change) AFTER \(change)\(change == "UPDATE" ? columns : "") ON main.\(table)
                    BEGIN SELECT chat_changed(\(row)account_id,\(chat.replacingOccurrences(of: "row.", with: row))); END
                    """)
            }
        }
        tracksChatChanges = true
    }
}
