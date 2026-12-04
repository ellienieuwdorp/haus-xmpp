import Foundation
import MessageStore
import XMPPProtocol

extension OMEMOService {
    /// Whether `xml` is exactly the group message or update we sealed under `id`, for recipients all still trusted.
    public func sealedForGroup(account: String, id: String, xml: String) async throws -> Bool {
        let room: String, wire: Data?
        if let update = try await store.update(accountID: account, updateID: id) {
            room = update.chatID
            wire = try await store.updateWire(accountID: account, updateID: id)
        } else if let message = try await store.message(accountID: account, messageID: id), message.isOutgoing, message.senderID == account {
            room = message.chatID
            wire = try await store.encryptedOutgoing(accountID: account, messageID: id)
        } else { return false }
        guard let wire, let saved = try? JSONDecoder().decode(PreparedEnvelope.self, from: wire), saved.groupMembers != nil,
              try XMPPClient.encryptedGroupMessageXML(room: room, envelope: saved.envelope, id: id) == xml else { return false }
        let devices = try await load(account).1.devices
        return saved.recipientIdentities.allSatisfy { recipient in
            devices.contains { $0.id == recipient && $0.trust.permitsEncryption }
        }
    }
}
