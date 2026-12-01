import Foundation
import MessageStore
import SwiftUI

enum ChatListOrder {
    static func sorted(_ chats: [ChatSummary]) -> [ChatSummary] { pinned(chats) + unpinned(chats) }

    // Pin order; ties, which the store never writes, keep the given order.
    static func pinned(_ chats: [ChatSummary]) -> [ChatSummary] {
        chats.enumerated().compactMap { item in item.element.pinOrder.map { (order: $0, offset: item.offset, chat: item.element) } }
            .sorted { ($0.order, $0.offset) < ($1.order, $1.offset) }.map(\.chat)
    }

    // Newest last message first; a chat without one goes last, and ties keep the given order.
    static func unpinned(_ chats: [ChatSummary]) -> [ChatSummary] {
        chats.enumerated().filter { !$0.element.isPinned }.sorted { a, b in
            let da = a.element.lastMessageAt ?? .distantPast, db = b.element.lastMessageAt ?? .distantPast
            return da != db ? da > db : a.offset < b.offset
        }.map(\.element)
    }

    // One place earlier (negative) or later; the ends stay where they are.
    static func moving(_ id: String, by delta: Int, in ids: [String]) -> [String] {
        guard let index = ids.firstIndex(of: id) else { return ids }
        var moved = ids
        moved.insert(moved.remove(at: index), at: min(max(index + delta, 0), ids.count - 1))
        return moved
    }

    static func neighbour(of selection: String?, in ids: [String], forward: Bool) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let selection, let index = ids.firstIndex(of: selection) else { return forward ? ids.first : ids.last }
        return ids[(index + (forward ? 1 : ids.count - 1)) % ids.count]
    }
}

extension AppModel {
    func markChatRead(_ chatID: String) async { await markChatsRead([chatID]) }

    // The current account's chats, so Mark All as Read never reaches another account's.
    var unreadChatIDs: [String] { chats.filter { $0.unreadCount > 0 }.map(\.id) }

    var pinnedChats: [ChatSummary] { ChatListOrder.pinned(chats) }

    // A write that fails sets `error` and reports `.alreadyPinned`: no new pin, and no reason to offer room.
    func pin(_ chatID: String) async -> PinOutcome {
        guard let store else { return .alreadyPinned }
        let account = accountID
        do {
            let outcome = try await store.pin(accountID: account, chatID: chatID)
            guard accountID == account else { return outcome }
            if case .pinned = outcome { showPins(pinnedChats.map(\.id) + [chatID]) }
            await refresh(.chats)
            return outcome
        } catch {
            if accountID == account { self.error = "Could not pin this chat." }
            return .alreadyPinned
        }
    }

    func unpin(_ chatID: String) async {
        let pins = pinnedChats.map(\.id)
        guard pins.contains(chatID) else { return }
        await writePins(pins.filter { $0 != chatID }) { store, account in try await store.unpin(accountID: account, chatID: chatID) }
    }

    func movePins(fromOffsets source: IndexSet, toOffset destination: Int) async {
        var pins = pinnedChats.map(\.id)
        pins.move(fromOffsets: source, toOffset: destination)
        await setPinOrder(pins)
    }

    // VoiceOver's Move Earlier (-1) and Move Later (+1).
    func movePin(_ chatID: String, by delta: Int) async {
        await setPinOrder(ChatListOrder.moving(chatID, by: delta, in: pinnedChats.map(\.id)))
    }

    func togglePin(_ chat: ChatSummary) async {
        if chat.isPinned { await unpin(chat.id); return }
        let account = accountID
        let outcome = await pin(chat.id)
        if outcome == .limitReached, accountID == account { pinLimitReached = true }
    }

    private func setPinOrder(_ pins: [String]) async {
        guard pins != pinnedChats.map(\.id) else { return }
        await writePins(pins) { store, account in try await store.setPinOrder(accountID: account, orderedChatIDs: pins) }
    }

    // Shows `pins` at once, then writes; the reload that follows shows what the store holds, also after a failure.
    private func writePins(_ pins: [String], _ write: (MessageStore, String) async throws -> Void) async {
        guard let store else { return }
        let account = accountID
        showPins(pins)
        do { try await write(store, account) } catch {
            if accountID == account { self.error = "Could not update pinned chats." }
        }
        guard accountID == account else { return }
        await refresh(.chats)
    }
}
