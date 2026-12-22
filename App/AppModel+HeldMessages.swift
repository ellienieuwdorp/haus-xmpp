import MessageStore
import MessagingCore
import OMEMO

extension AppModel {
    // Chats just joined (accepted, written to, or a contact's), and those holding more than the list shows: a message stored
    // as the user joined missed that moment. The list then shows it, so it is tried once.
    nonisolated static func sendersToOpen(_ chats: [String], shown: [ChatSummary], retained: Set<String>, held: [String: HeldMessages],
                                          rooms: Set<String>) -> [String] {
        let tried = Dictionary(shown.filter { !$0.isRequest }.map { ($0.id, $0.heldCount) }, uniquingKeysWith: max)
        return chats.filter { chat in
            retained.contains(chat) && !rooms.contains(chat) && tried[chat].map { $0 < held[chat]?.count ?? 0 } ?? true
        }
    }

    func openHeldMessages(from senders: [String]) async {
        guard !senders.isEmpty, !isDemo, hasTransportOwnership, transportWanted, !quiescing, session.isReady,
              let encryption = engine.encryption, let client else { return }
        engine.activeOperations += 1
        defer { engine.activeOperations -= 1 }
        let account = accountID, token = engine.generation
        for sender in senders {
            // Connection setup retries them all, so a failure only delays them.
            try? await encryption.retryPendingIncoming(account: account, transport: client, sender: sender)
            guard engine.generation == token, accountID == account else { return }
        }
        await engine.flushEncryptionControls(account: account, client: client)
        guard engine.generation == token, accountID == account else { return }
        await refresh()
    }
}
