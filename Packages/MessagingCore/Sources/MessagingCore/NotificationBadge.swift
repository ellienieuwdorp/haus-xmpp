import Foundation
import MessageStore
import XMPPProtocol

/// The one badge rule for the extension and the app.
public enum NotificationBadge {
    /// `unread` is each chat's `UnreadMessages.badgeCount`. Message requests, muted and blocked chats do not count.
    public static func count(unread: [String: Int], settings: [String: ChatNotificationSetting], blocklist: XMPPBlocklist = XMPPBlocklist(),
                             requests: Set<String> = [], now: Date = Date()) -> Int {
        unread.reduce(0) { total, entry in
            requests.contains(entry.key) || settings[entry.key]?.isMuted(at: now) == true || blocklist.blocks(entry.key) ? total : total + max(0, entry.value)
        }
    }

    public static func count(store: MessageStore, accountID: String, blocklist: XMPPBlocklist = XMPPBlocklist(), now: Date = Date()) async throws -> Int {
        count(unread: try await store.unreadMessages(accountID: accountID).mapValues(\.badgeCount),
              settings: try await store.chatNotificationSettings(accountID: accountID), blocklist: blocklist,
              requests: Set(try await store.messageRequests(accountID: accountID).keys), now: now)
    }
}
