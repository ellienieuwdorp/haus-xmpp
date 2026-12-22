import Foundation
import MessageStore
import XMPPProtocol

extension AppModel {
    func isMessageRequest(_ chatID: String) -> Bool { chats.contains { $0.id == chatID && $0.isRequest } }

    func waitsForAcceptance(_ event: XMPPEvent) -> Bool {
        guard case .encryptedMessage(let message) = event else { return false }
        return isMessageRequest(JID.normalizedBare(message.from) ?? message.from)
    }

    func heldMessages(in chatID: String) -> Int { chats.first { $0.id == chatID }?.heldCount ?? 0 }

    func showsDeviceReview(_ chatID: String) -> Bool { !isMessageRequest(chatID) && (encryptionNeedsReview || encryptionIncomingReview) }

    // Presence is asked for, shared and shown only here.
    func isDirectChat(_ chatID: String) -> Bool {
        chatID != accountID && !isGroup(chatID) && chats.contains { $0.id == chatID && (!$0.isRequest || lastSeenTracker.isContact(chatID)) }
    }

    // Only the app knows the roster, so a contact's first message is stored as a request and accepted here.
    // A sender whose ciphertext alone is retained gets a chat too, for its review and for pinning.
    func chatsAcceptingContacts(store: MessageStore, account: String, retained: Set<String>, rooms: Set<String>) async throws -> [StoredChat] {
        var stored = try await store.chats(accountID: account)
        let missing = retained.subtracting(stored.map(\.id))
        for peer in missing {
            if rooms.contains(peer) { try await store.upsertChat(accountID: account, chatID: peer, title: peer) } else {
                try await store.openChat(accountID: account, chatID: peer, senderID: peer, isOutgoing: false, sentAt: .distantPast)
            }
        }
        if !missing.isEmpty { stored = try await store.chats(accountID: account) }
        guard accountID == account else { return stored }
        let contacts = stored.filter { $0.request != nil && lastSeenTracker.isContact($0.id) }.map(\.id)
        if !contacts.isEmpty {
            try await store.acceptRequests(accountID: account, chatIDs: contacts)
            stored = try await store.chats(accountID: account)
            guard accountID == account else { return stored }
        }
        let held = retained.isEmpty ? [:] : try await store.heldMessages(accountID: account)
        guard accountID == account else { return stored }
        let senders = Self.sendersToOpen(stored.filter { $0.request == nil }.map(\.id), shown: chats, retained: retained, held: held, rooms: rooms)
        if !senders.isEmpty { Task { await openHeldMessages(from: senders) } }
        return stored
    }

    func acceptRequest(_ chatID: String) async {
        let account = accountID
        guard let store else { return }
        do { try await store.acceptRequests(accountID: account, chatIDs: [chatID]) } catch {
            self.error = "Couldn’t accept the request. Try again."
            return
        }
        guard accountID == account else { return }
        await refresh(.chats)
        guard accountID == account else { return }
        startOutbox()
        // The server ignores an approval nobody asked for, and a resumed stream doesn't repeat what they asked.
        await answerSubscription(XMPPSubscriptionEvent(from: chatID, kind: .subscribe))
        guard accountID == account else { return }
        await loadAvatar(for: chatID)
        guard accountID == account, shownChatID == chatID else { return }
        await openChat(chatID)
    }

    // Stays on this device: the sender isn't told and may write again, which brings the request back.
    func declineRequest(_ chatID: String) async {
        let account = accountID
        guard let store else { return }
        do { try await store.declineRequest(accountID: account, chatID: chatID, at: .now) } catch {
            self.error = "Couldn’t decline the request. Try again."
            return
        }
        await DeliveredNotificationCleaner.removeThread(accountID: account, chatID: chatID)
        guard accountID == account else { return }
        await refresh(.chats)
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
        for kind in kinds { try? await client.sendSubscription(kind, to: event.from, name: nameForContacts) }
    }
}
