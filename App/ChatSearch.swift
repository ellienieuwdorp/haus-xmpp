import Foundation
import MessageStore
import XMPPProtocol

struct ChatSearch {
    let term: String
    let address: String?

    init(_ text: String) {
        term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let jid = JID(term), jid.localpart != nil, jid.resourcepart == nil {
            address = jid.bare
        } else {
            address = nil
        }
    }

    private func matches(_ id: String, name: String) -> Bool {
        term.isEmpty || address == id || name.localizedStandardContains(term) || id.localizedStandardContains(term)
    }

    func chats(in chats: [ChatSummary]) -> [ChatSummary] {
        ChatListOrder.sorted(term.isEmpty ? chats : chats.filter { matches($0.id, name: $0.displayTitle) })
    }

    struct Contact: Identifiable {
        let id: String
        let name: String
    }

    // Only the live roster establishes membership. A saved name may outlive the contact.
    func contacts(in tracker: LastSeenTracker, account: String, names: PeerNames, excluding listed: Set<String>, blocked: XMPPBlocklist) -> [Contact] {
        guard !account.isEmpty else { return [] }
        return tracker.roster.keys.compactMap { id -> Contact? in
            guard id != account, !listed.contains(id), tracker.isContact(id) else { return nil }
            let name = ContactName.display(for: id, title: names.name(of: id))
            guard matches(id, name: name), blocked.isEmpty || !blocked.blocks(id) else { return nil }
            return Contact(id: id, name: name)
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

extension AppModel {
    func createChat(_ recipient: String) async -> String? {
        // `Bob@Example.org` is the chat the server's `bob@example.org` replies land in.
        let account = accountID
        guard !account.isEmpty, let recipient = ChatSearch(recipient).address, let store else {
            error = "Enter a contact address such as name@example.org."
            return nil
        }
        // A room never becomes a direct chat, even while the list does not show it.
        if isGroup(recipient) { return recipient }
        guard isDemo || !isLabAccount || recipient.hasSuffix("@" + accountDomain) else {
            error = "Lab accounts only message other accounts on the same lab server."
            return nil
        }
        do {
            try await store.createChatIfMissing(accountID: account, chatID: recipient, title: recipient)
            guard accountID == account else { return nil }
            await refresh()
            guard accountID == account else { return nil }
            return recipient
        } catch {
            if accountID == account { self.error = "Could not create conversation." }
            return nil
        }
    }
}
