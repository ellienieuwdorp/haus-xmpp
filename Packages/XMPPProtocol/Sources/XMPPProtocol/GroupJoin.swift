import Foundation

/// Why the last join did not let us in. Another join, or being admitted after all, clears it.
public enum XMPPGroupJoinFailure: Error, Sendable, Equatable {
    /// The room's error to our presence, by its RFC 6120 condition.
    case refused(condition: String)
    /// Nothing came back in time.
    case unanswered
}

extension GroupRoomState {
    // Another member holds the nickname. Our own address is the one other nickname that no member can mistake for someone
    // else's; a second conflict is final, so a nickname is never taken over.
    mutating func nicknameAfterConflict(account: String) -> String? {
        guard joinFailure == .refused(condition: "conflict"), nickname != account, GroupChatWire.validNickname(account) else { return nil }
        nickname = account
        joinFailure = nil
        revision &+= 1
        return account
    }
}

struct GroupOccupantStanding: Equatable {
    let affiliation: String
    let role: String?
}

extension XMPPClient {
    /// From the presence that asks to the room's answer, a nickname conflict's second try included.
    public static let groupJoinTimeout: Duration = .seconds(30)

    /// Returns once the join is sent. The room's answer, or none within `limit`, arrives as `.groupPresence`; until our own
    /// presence admits us the room is not joined, and `groupRoomJoinFailure` says why.
    public func joinGroupRoom(_ room: String, nickname: String, within limit: Duration = XMPPClient.groupJoinTimeout) async throws -> XMPPGroupRoomSnapshot {
        guard GroupChatWire.validNickname(nickname) else { throw XMPPGroupError.invalidMessage }
        let token = generation
        do { _ = try await refreshGroupRoom(room) }
        // A lost connection fails its queries the same way, and says nothing about the room.
        catch XMPPClientError.timedOut where generation == token { throw XMPPGroupJoinFailure.unanswered }
        guard var state = groupRooms[room] else { throw XMPPGroupError.notJoined }
        state.requestNickname(nickname)
        let attempt = UUID()
        state.joinAttempt = attempt
        groupRooms[room] = state
        let snapshot = try XMPPGroupRoomSnapshot(room: room, members: state.members, revision: state.revision, joined: state.sendable)
        Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            await self?.joinWentUnanswered(room, attempt: attempt)
        }
        try await sendJoin(room, nickname: nickname)
        return snapshot
    }

    private func sendJoin(_ room: String, nickname: String) async throws {
        try await groupWrite("<presence to='\(xmlEscaped(room + "/" + nickname))'><x xmlns='\(GroupChatWire.muc)'><history maxstanzas='0'/></x></presence>")
    }

    private func joinWentUnanswered(_ room: String, attempt: UUID) {
        guard groupRooms[room]?.joinAttempt == attempt else { return }
        groupRooms[room]?.joinAttempt = nil
        groupRooms[room]?.joined = false
        groupRooms[room]?.joinFailure = .unanswered
        // A full event buffer ends the connection by itself.
        try? emit(.groupPresence(room: room))
    }

    func receiveGroupPresence(_ node: XMLNode, room: String) async throws {
        guard let account = OMEMOWire.bareJID(boundJID) else { throw XMPPClientError.notConnected }
        guard var state = groupRooms[room] else { return }
        let before = state
        GroupChatWire.applyPresence(node, room: room, account: account, state: &state)
        let retry = state.nicknameAfterConflict(account: account)
        if state.joinFailure != nil { state.joinAttempt = nil }
        groupRooms[room] = state
        if let retry { try await sendJoin(room, nickname: retry) }
        guard state != before else { return }
        try emit(.groupPresence(room: room))
    }

    // The members are read again, never taken from the notice.
    func receiveAffiliationNotice(_ node: XMLNode, room: String) throws {
        guard groupRooms[room]?.joined == true, GroupChatWire.isAffiliationNotice(node) else { return }
        groupRooms[room]?.revision &+= 1
        try emit(.groupPresence(room: room))
    }

    public func groupRoomJoinFailure(_ room: String) -> XMPPGroupJoinFailure? { groupRooms[room]?.joinFailure }

    /// The nickname a joined room knows us by: the one asked for, the one it assigned, or our address after a conflict.
    public func groupRoomNickname(_ room: String) -> String? { groupRooms[room].flatMap { $0.joined ? $0.nickname : nil } }

    /// What the people in a room call themselves there, by address.
    public func groupRoomNicknames(_ room: String) -> [String: String] {
        let occupants = (groupRooms[room]?.occupants ?? [:]).sorted { $0.key < $1.key }
        return Dictionary(occupants.map { ($0.value, String($0.key.dropFirst(room.count + 1))) }, uniquingKeysWith: { first, _ in first })
    }

    /// A room let us in and nobody has taken it yet. What it archived before our presence reached no live session, so its
    /// archive needs a look from after the join.
    public var hasAdmittedRooms: Bool { groupRooms.values.contains(where: \.admitted) }

    /// Of `rooms`, or of all, those that let us in since they were last taken.
    public func takeAdmittedRooms(among rooms: Set<String>? = nil) -> Set<String> {
        let taken = Set(groupRooms.filter { $0.value.admitted && rooms?.contains($0.key) != false }.keys)
        for room in taken { groupRooms[room]?.admitted = false }
        return taken
    }
}
