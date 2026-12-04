import Foundation
import MessageStore
import MessagingCore
import XMPPProtocol

extension AppModel {
    func isRemovedFromGroup(_ chatID: String) -> Bool { groupChats[chatID]?.removal != nil }

    // A blocked chat, a message request, or a group that does not let us in, shows a bar in the composer's place and
    // sends nothing.
    func composerless(_ chatID: String) -> Bool {
        isBlocked(chatID) || isMessageRequest(chatID) || isRemovedFromGroup(chatID) || groupChats[chatID]?.joinFailure != nil
    }

    // A chat the user had keeps its title. What the room said before the chat was there has not been stored.
    func saveJoinedRoom(_ room: String, account: String, client: XMPPClient, store: MessageStore) async throws {
        try await store.createChatIfMissing(accountID: account, chatID: room, title: String(room.prefix { $0 != "@" }))
        try await store.setGroupNickname(accountID: account, room: room, nickname: nickname(in: room, account: account))
        let details = await client.groupRoomDetails(room)
        try await store.setRoomDetails(accountID: account, room: room, name: details.name, subject: details.subject)
    }

    func saveNickname(_ nickname: String, in room: String, account: String) {
        preferences.set(nickname, forKey: "groupNickname.\(account).\(room)")
    }

    // A nickname the room changed is kept. Our address only stands in while another member holds ours.
    func adoptNickname(in room: String, client: XMPPClient, token: UUID) async {
        let account = accountID
        guard let nickname = await client.groupRoomNickname(room), engine.generation == token, accountID == account,
              nickname != account, nickname != self.nickname(in: room, account: account) else { return }
        saveNickname(nickname, in: room, account: account)
        // Mention detection is best effort.
        try? await store?.setGroupNickname(accountID: account, room: room, nickname: nickname)
    }

    func rejoinGroup(_ room: String) async {
        guard groupChats[room]?.canRejoin == true else { return }
        if isDemo { roomRejoined(room, joined: true); return }
        guard hasTransportOwnership, transportWanted, !quiescing, isConnected, encryptionReady, let client else {
            error = "Connect before joining a group."
            return
        }
        let account = accountID, token = engine.generation
        roomRejoinStarted(room)
        do {
            _ = try await client.joinGroupRoom(room, nickname: nickname(in: room, account: account))
        } catch {
            guard engine.generation == token, accountID == account else { return }
            roomRejoinFailed(room, error: error)
        }
    }
}
