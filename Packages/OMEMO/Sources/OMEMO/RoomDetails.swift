import MessageStore
import XMPPProtocol

extension OMEMOService {
    /// True when something shown changed. A room the user has no chat for is ignored.
    public func receiveRoomDetails(account: String, room: String, details: XMPPRoomDetails) async -> Bool {
        (try? await store.setRoomDetails(accountID: account, room: room, name: details.name, subject: details.subject)) ?? false
    }
}
