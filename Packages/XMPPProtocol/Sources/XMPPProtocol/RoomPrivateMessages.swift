// A message from or to one occupant (XEP-0045 §7.5) names the room's address, and only the room vouches for who wrote
// it, so it must never become a chat with the room or an event in the room's own chat.
enum RoomPrivateMessages {
    // Also true for a reaction, retraction, receipt or ciphertext of the room itself. Its other messages carry
    // invitations, and a bounce from any address is ours.
    static func contains(_ node: XMLNode, account: String, rooms: Set<String>) -> Bool {
        guard !rooms.isEmpty, !["groupchat", "error"].contains(node.attributes["type"] ?? ""),
              let sender = node.attributes["from"].flatMap({ JID($0) }),
              let peer = sender.bare == account ? node.attributes["to"].flatMap({ JID($0) }) : sender,
              rooms.contains(peer.bare) else { return false }
        return peer.resourcepart != nil || OMEMOWire.hasEncryptedContent(node) || XMPPClient.parsedReaction(node) != nil
            || XMPPClient.parsedRetraction(node) != nil || XMPPClient.parsedReceipt(node) != nil
    }
}

extension XMPPClient {
    func restoreSession(accountID: String) async throws -> XMPPStreamManagementSnapshot? {
        knownRooms = try await streamManagement?.persistence.knownRooms() ?? []
        return try await streamManagement?.restore(accountID: accountID)
    }
}
