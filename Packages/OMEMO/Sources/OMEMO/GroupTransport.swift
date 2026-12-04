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
    func readGroupMembersLocked(account: String, room: String, transport: any OMEMOGroupTransport) async throws -> [String] {
        let snapshot = try await transport.refreshGroupRoom(room)
        guard snapshot.room == room, snapshot.members.contains(account) else { throw XMPPGroupError.incompleteMembership }
        let (revision, old) = try await load(account)
        var state = old
        state.groupRooms[room] = snapshot.members
        try await save(state, revision: revision, account: account)
        return snapshot.members
    }
}
