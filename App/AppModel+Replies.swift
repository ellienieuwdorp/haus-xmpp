import MessageStore
import OMEMO

extension AppModel {
    // Stored so a restart or a queued retry sends the same words.
    func replySnapshot(of source: ChatMessage, in chatID: String) -> MessageReply {
        MessageReply(messageID: source.id, senderID: source.senderID, body: source.quoteText,
                     wireID: ComposerPlan.replyWireID(of: source, isGroup: isGroup(chatID)), mediaType: source.attachment?.mediaType)
    }

    // A file's body must stay exactly its link, so the reply can only be the XEP-0461 reference without a quote: that
    // needs an own sent direct message to name and a modern OMEMO envelope (legacy would put it in clear).
    func canReplyWithFilesAlone(to source: ChatMessage, in chatID: String) -> Bool {
        Self.filesAloneCanReply(to: source, accountID: accountID, chatID: chatID, isGroup: isGroup(chatID), isDemo: isDemo,
                                chatProfile: encryptionOverviewChatID == chatID ? encryptionOverview?.profile : nil)
    }
}
