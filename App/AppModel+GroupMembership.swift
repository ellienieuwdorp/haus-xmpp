import Foundation
import MessageStore
import MessagingCore
import OMEMO
import XMPPProtocol

extension AppModel {
    func isRemovedFromGroup(_ chatID: String) -> Bool { groupChats[chatID]?.removal != nil }

    func canSend(to chatID: String) -> Bool {
        guard isGroup(chatID) else { return true }
        return isConnected && encryptionReady && groupChats[chatID]?.joined == true
    }

    // A bar takes the composer's place in a blocked chat, a message request and a group that does not let us in.
    func composerless(_ chatID: String) -> Bool {
        isBlocked(chatID) || isMessageRequest(chatID) || isRemovedFromGroup(chatID) || groupChats[chatID]?.joinFailure != nil
    }

    // An encryption reset forgets its rooms, and a room not known to be one would pass for a person under its own name.
    func everyGroupRoom(account: String, encryption: OMEMOService, store: MessageStore) async throws -> [String: [String]] {
        let joined = try await store.roomsWithNickname(accountID: account).map { ($0, [String]()) }
        return try await encryption.knownGroupRooms(account: account).merging(joined) { known, _ in known }
    }

    // A chat the user had keeps its title. What the room said before the chat was there has not been stored.
    func saveJoinedRoom(_ room: String, account: String, client: XMPPClient, store: MessageStore) async throws {
        try await store.createChatIfMissing(accountID: account, chatID: room, title: String(room.prefix { $0 != "@" }))
        try await store.setGroupNickname(accountID: account, room: room, nickname: nickname(in: room, account: account))
        let details = await client.groupRoomDetails(room)
        try await store.setRoomDetails(accountID: account, room: room, name: details.name, subject: details.subject)
    }

    func nickname(in room: String, account: String) -> String {
        preferences.string(forKey: "groupNickname.\(account).\(room)") ?? String(account.prefix { $0 != "@" })
    }

    func groupFailure(_ error: any Error) -> String { GroupChatState.failure(error) }

    func saveNickname(_ nickname: String, in room: String, account: String) {
        preferences.set(nickname, forKey: "groupNickname.\(account).\(room)")
    }

    // A nickname the room changed is kept. Our address only stands in while another member holds ours.
    func adoptNickname(in room: String, client: XMPPClient, token: UUID) async {
        let account = accountID
        groupAdmitted(room)
        guard let nickname = await client.groupRoomNickname(room), engine.generation == token, accountID == account,
              nickname != account, nickname != self.nickname(in: room, account: account) else { return }
        saveNickname(nickname, in: room, account: account)
        // Mention detection is best effort.
        try? await store?.setGroupNickname(accountID: account, room: room, nickname: nickname)
    }

    func roomRejoinStarted(_ room: String) { updateGroup(room) { $0.noteRejoining() } }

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
            try await willJoinGroup(room, account: account, fromList: false)
            guard engine.generation == token, accountID == account else { return }
            _ = try await client.joinGroupRoom(room, nickname: nickname(in: room, account: account))
        } catch {
            guard engine.generation == token, accountID == account else { return }
            roomRejoinFailed(room, error: error)
        }
    }
}
