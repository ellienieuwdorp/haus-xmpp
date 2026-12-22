import MessageStore
import MessagingCore
import OMEMO

extension AppModel {
    // Joined by accepting a request, by writing (here or on another device), or because the sender is a contact.
    nonisolated static func sendersJoined(_ chats: [String], shown: [ChatSummary], retained: Set<String>, rooms: Set<String>) -> [String] {
        let joined = Set(shown.filter { !$0.isRequest }.map(\.id)).union(rooms)
        return chats.filter { retained.contains($0) && !joined.contains($0) }
    }

    func openHeldMessages(from senders: [String]) async {
        guard !senders.isEmpty, !isDemo, hasTransportOwnership, transportWanted, !quiescing, session.isReady,
              let encryption = engine.encryption, let client else { return }
        engine.activeOperations += 1
        defer { engine.activeOperations -= 1 }
        let account = accountID, token = engine.generation
        for sender in senders {
            // Connection setup retries every held message, so a failure here only delays them.
            try? await encryption.retryPendingIncoming(account: account, transport: client, reasons: [.trustPending], sender: sender)
            guard engine.generation == token, accountID == account else { return }
        }
        await engine.flushEncryptionControls(account: account, client: client)
        guard engine.generation == token, accountID == account else { return }
        await refresh()
    }
}
