import Foundation
import MessageStore
import OMEMO
@testable import HausXMPP

@MainActor
final class FakeConversationSource: ConversationSource {
    var accountID = "me@example.org"
    var isDemo = false
    var messages: [ChatMessage] = []
    var messagesLoadedFor: String? = "alex@example.org"
    var timelineListing = TimelineListing()
    var timelineResults: TimelineFilter.Results?
    var isSearchSlow = false
    var messageReactions: [String: [AuthenticatedReaction]] = [:]
    var messageReceipts: [String: MessageEventKind] = [:]
    var attachmentFiles: [String: URL] = [:]
    var attachmentDownloads: [String: AttachmentDownloadState] = [:]
    var linkPreviews: [String: FetchedLinkPreview] = [:]
    var linkPreviewUploadHosts: Set<String> = []
    var encryptionOverview: EncryptionOverview?
    var openChatTyping: [String]?
    let openUnread = OpenChatUnread()
    var groups: Set<String> = []
    var reactable = false
    func isGroup(_ chatID: String) -> Bool { groups.contains(chatID) }
    var peerNames = PeerNames()
    func names(in room: String, including people: [String]) -> [String: String] { peerNames.names(in: room, including: people) }
    func canSend(to chatID: String) -> Bool { true }
    func canReact(to message: StoredMessage) -> Bool { reactable }
    var revisable: Set<String> = []
    func canRevise(_ message: StoredMessage) -> Bool { revisable.contains(message.id) }
    func isBackfilling(chat: String) -> Bool { false }
    var blocked: Set<String> = []
    func isBlocked(_ chatID: String) -> Bool { blocked.contains(chatID) }
    var held = 0
    func heldMessages(in chatID: String) -> Int { held }
    func linkPreviewDisplayed(_ messageID: String) {}
    // The rule itself is `LinkPreviewPolicyTests`'.
    var fetchedFor: Set<String> = ["alex@example.org"]
    func mayFetchLinkPreview(for message: StoredMessage) -> Bool { fetchedFor.contains(message.senderID) }
}
