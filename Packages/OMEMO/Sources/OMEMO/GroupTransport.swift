import XMPPProtocol

public protocol OMEMOGroupTransport: OMEMOTransport {
    func refreshGroupRoom(_ room: String) async throws -> XMPPGroupRoomSnapshot
    /// With `reusingValidation`, a list read on this connection that no presence spoke against may answer.
    func refreshGroupRoom(_ room: String, reusingValidation: Bool) async throws -> XMPPGroupRoomSnapshot
}
extension OMEMOGroupTransport {
    public func refreshGroupRoom(_ room: String, reusingValidation: Bool) async throws -> XMPPGroupRoomSnapshot {
        try await refreshGroupRoom(room)
    }
}
extension XMPPClient: OMEMOGroupTransport {}

public struct PreparedGroupMessage: Sendable {
    public let envelope: XMPPOMEMOEnvelope
    public let members: [String]
}

extension OMEMOService {
    // A list read since the message arrived already answers for its sender; one that does not name them is read again.
    func readGroupMembersLocked(account: String, for message: XMPPEncryptedGroupMessage, transport: any OMEMOGroupTransport) async throws -> [String] {
        var snapshot = try await transport.refreshGroupRoom(message.room, reusingValidation: true)
        if !snapshot.members.contains(message.sender) { snapshot = try await transport.refreshGroupRoom(message.room) }
        guard snapshot.room == message.room, snapshot.members.contains(account) else { throw XMPPGroupError.incompleteMembership }
        let (revision, old) = try await load(account)
        var state = old
        state.noteMembers(snapshot.members, of: message.room)
        try await save(state, revision: revision, account: account)
        return snapshot.members
    }
}
