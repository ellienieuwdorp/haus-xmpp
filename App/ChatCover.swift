import Foundation
import MessageStore
import MessagingCore

// On iPhone the open chat stays loaded under its own pages, so the media page keeps its attachment state. Off screen it
// reads nothing and its banners show; its delivered notifications clear once each time it comes on screen.
struct ChatCover {
    var chatID: String?
    var clearedFor: String?

    func shown(_ openChatID: String?) -> String? { openChatID == chatID ? nil : openChatID }
}

extension AppModel {
    func coverChat(_ chatID: String?) {
        guard chatCover.chatID != chatID else { return }
        chatCover.chatID = chatID
        syncShownChat()
        clearShownChatNotifications()
    }

    func syncShownChat() {
        if chatCover.clearedFor != shownChatID { chatCover.clearedFor = nil }
        syncShownChatAttention()
    }

    func syncShownChatAttention() {
        ForegroundNotificationState.shared.openChatID = Self.attention.bannerHiddenChat(lifecycle, openChatID: shownChatID)
        syncReading()
    }

    func clearShownChatNotifications() {
        guard let chatID = shownChatID, chatCover.clearedFor != chatID,
              Self.attention.clearsNotifications(of: chatID, lifecycle, openChatID: chatID) else { return }
        chatCover.clearedFor = chatID
        let account = accountID
        if !isDemo { Task { await DeliveredNotificationCleaner.removeThread(accountID: account, chatID: chatID) } }
        guard transportWanted, hasTransportOwnership, !quiescing, let store else { return }
        // Reactions have no read state. Lease only: an extension may be posting them; acquiring it repeats this.
        Task { try? await store.dismissReactionNotifications(accountID: account, chatID: chatID) }
    }
}
