import Foundation
import MessageStore
import XMPPProtocol

extension AppModel {
    func isMessageRequest(_ chatID: String) -> Bool { chats.contains { $0.id == chatID && $0.isRequest } }

    func isDirectChat(_ chatID: String) -> Bool {
        chatID != accountID && !isGroup(chatID) && chats.contains { $0.id == chatID && !$0.isRequest }
    }

    // Only the app knows the roster, so a contact's first message is stored as a request and accepted here.
    func chatsAcceptingContacts(store: MessageStore, account: String) async throws -> [StoredChat] {
        let stored = try await store.chats(accountID: account)
        guard accountID == account else { return stored }
        let contacts = stored.filter { $0.request != nil && lastSeenTracker.isContact($0.id) }.map(\.id)
        guard !contacts.isEmpty else { return stored }
        try await store.acceptRequests(accountID: account, chatIDs: contacts)
        return try await store.chats(accountID: account)
    }

    func answerSubscription(_ event: XMPPSubscriptionEvent) async {
        let account = accountID
        guard event.kind == .subscribe, !isDemo, event.from != account, let client else { return }
        // Unsubscribe/unsubscribed need no answer; the roster push that follows records the change.
        switch lastSeenTracker.answerSubscribe(from: event.from, sharesLastSeen: accountPreferences.lastSeen, inAcceptedChat: isDirectChat(event.from)) {
        case .approve(let alsoSubscribe): await answer(event, with: alsoSubscribe ? [.subscribed, .subscribe] : [.subscribed], client: client)
        case .deny: await answer(event, with: [.unsubscribed], client: client)
        case .leavePending: break
        }
    }

    private func answer(_ event: XMPPSubscriptionEvent, with kinds: [XMPPSubscriptionRequest], client: XMPPClient) async {
        // The server asks again at every login until it gets an answer.
        for kind in kinds { try? await client.sendSubscription(kind, to: event.from) }
    }
}
