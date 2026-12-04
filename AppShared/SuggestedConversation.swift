import Foundation
import MessageStore
import MessagingCore

// Built the same way by the app and the share extension, named as the chat's notifications name it.
// `OutgoingDonation.donate` reads each link again before donating.
struct SuggestedConversation {
    static let nameLimit = 40

    let accountID: String
    let names: PeerNames
    let links: [String: ContactLink]

    func outgoing(chatID: String, avatarHash: String?, roomMembers: [String]?) -> OutgoingConversation {
        let title = String(ContactName.display(for: chatID, title: names.name(of: chatID)).prefix(Self.nameLimit))
        guard let roomMembers else {
            let link = links[chatID]
            return .direct(accountID: accountID, chatID: chatID, displayName: title, avatarHash: ContactLink.avatarHash(verified: avatarHash, link: link),
                           contactIdentifier: link?.usableContactIdentifier)
        }
        let shown = names.names(in: chatID, including: roomMembers)
        let members = roomMembers.map { member in
            NotificationCommunication.Person(handle: member, displayName: String((shown[member] ?? member).prefix(Self.nameLimit)), avatarHash: nil,
                                             contactIdentifier: links[member]?.usableContactIdentifier)
        }
        return .room(accountID: accountID, room: chatID, title: title, avatarHash: avatarHash, members: members)
    }
}
