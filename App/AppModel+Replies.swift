import MessageStore
import OMEMO

extension AppModel {
    // A file's body must stay exactly its link, so the reply can only be the XEP-0461 reference without a quote: that
    // needs an own sent direct message to name and a modern OMEMO envelope (legacy would put it in clear).
    func canReplyWithFilesAlone(to source: ChatMessage, in chatID: String) -> Bool {
        Self.filesAloneCanReply(to: source, accountID: accountID, chatID: chatID, isGroup: isGroup(chatID), isDemo: isDemo,
                                chatProfile: encryptionOverviewChatID == chatID ? encryptionOverview?.profile : nil)
    }
}
