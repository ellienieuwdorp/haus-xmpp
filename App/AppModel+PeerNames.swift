import Foundation
import MessageStore
import MessagingCore
import XMPPProtocol

extension AppModel {
    func chatName(for chatID: String) -> String {
        chats.first { $0.id == chatID }?.displayTitle ?? ContactName.display(for: chatID, title: peerNames.name(of: chatID))
    }

    func names(in room: String, including people: [String]) -> [String: String] {
        peerNames.names(in: room, including: (groupChats[room]?.members ?? []) + people)
    }

    // As the timeline names authors.
    func senderName(_ sender: String, isOutgoing: Bool, in chatID: String) -> String {
        if isOutgoing { return "You" }
        return isGroup(chatID) ? names(in: chatID, including: [sender])[sender] ?? sender : chatName(for: chatID)
    }

    func typingNames(in chatID: String) -> [String]? {
        typing[chatID].map { people in
            guard isGroup(chatID) else { return [chatName(for: chatID)] }
            let names = names(in: chatID, including: people)
            return people.map { names[$0] ?? $0 }
        }
    }

    func learnNames(_ names: [String: String?], from source: PeerNames.Source, replacingAll: Bool = false, token: UUID) async {
        let account = accountID
        guard !isDemo, let store,
              (try? await store.savePeerNames(accountID: account, from: source, names, replacingAll: replacingAll)) == true,
              engine.generation == token, accountID == account else { return }
        refreshSoon(.chats)
    }

    func learnRosterNames(_ items: [XMPPRosterItem], replacesAll: Bool, token: UUID) async {
        let names = items.map { ($0.jid, $0.subscription == .remove ? nil : $0.name) }
        await learnNames(Dictionary(names, uniquingKeysWith: { _, last in last }), from: .roster, replacingAll: replacesAll, token: token)
    }

    func learnNicknames(in room: String, token: UUID) async {
        guard isGroup(room), let client else { return }
        let nicknames = await client.groupRoomNicknames(room)
        guard engine.generation == token, !nicknames.isEmpty else { return }
        await learnNames(nicknames.mapValues { $0 }, from: .room(room), token: token)
    }
}
