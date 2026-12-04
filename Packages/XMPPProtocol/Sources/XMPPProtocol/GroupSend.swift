import Foundation

extension XMPPClient {
    /// An `XMPPGroupError` means the message was neither journaled nor written, so it can be sent again. Any other error
    /// may follow a write.
    public func sendEncryptedGroupMessage(room: String, envelope: XMPPOMEMOEnvelope, id: String,
                                           expectedMembers: [String]) async throws -> String {
        let snapshot: XMPPGroupRoomSnapshot
        do { snapshot = try await refreshGroupRoom(room, reusingValidation: true) }
        catch let error as XMPPGroupError { throw error }
        catch { throw XMPPGroupError.incompleteMembership }
        guard snapshot.joined else { throw XMPPGroupError.notJoined }
        guard snapshot.members == expectedMembers.sorted() else { throw XMPPGroupError.membershipChanged }
        try await groupWrite(GroupChatWire.outgoing(room: room, envelope: envelope, id: id), snapshot: snapshot)
        return id
    }
}
