import MessageStore
import OMEMO
import XMPPProtocol

extension AppModel {
    // A file's body must stay exactly its link, so the reply can only be the XEP-0461 reference without a quote: that
    // needs a direct message with an ID to name and a modern OMEMO envelope (legacy would put it in clear).
    func canReplyWithFilesAlone(to source: ChatMessage, in chatID: String) -> Bool {
        if isDemo { return !isGroup(chatID) }
        return Self.filesAloneCanReply(to: source, accountID: accountID, chatID: chatID, isGroup: isGroup(chatID),
                                       chatProfile: encryptionOverviewChatID == chatID ? encryptionOverview?.profile : nil)
    }

    nonisolated static func filesAloneCanReply(to source: ChatMessage, accountID: String, chatID: String, isGroup: Bool,
                                               chatProfile: XMPPOMEMOProfile?) -> Bool {
        source.accountID == accountID && source.chatID == chatID && !isGroup && chatProfile == .modern
            && ComposerPlan.replyWireID(of: source, isGroup: isGroup) != nil
    }
}
