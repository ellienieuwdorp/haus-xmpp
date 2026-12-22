import XCTest
import UserNotifications
import MessagingCore
@testable import HausXMPP

@MainActor final class NotificationNavigationTests: XCTestCase {
    func testColdLaunchKeepsLatestValidTapAndIgnoresDismissOrMalformedMetadata() async throws {
        let navigation = NotificationNavigation()
        let first = try XCTUnwrap(NotificationDestination(accountID: "synthetic", messageID: UUID().uuidString))
        let latest = try XCTUnwrap(NotificationDestination(accountID: "synthetic", messageID: UUID().uuidString))
        navigation.receive(userInfo: [NotificationDestination.userInfoKey: first.payload], actionIdentifier: UNNotificationDefaultActionIdentifier)
        navigation.receive(userInfo: [NotificationDestination.userInfoKey: latest.payload], actionIdentifier: UNNotificationDefaultActionIdentifier)
        navigation.receive(userInfo: [NotificationDestination.userInfoKey: first.payload], actionIdentifier: UNNotificationDismissActionIdentifier)
        navigation.receive(userInfo: [NotificationDestination.userInfoKey: ["url": "https://invalid.example"]],
                           actionIdentifier: UNNotificationDefaultActionIdentifier)
        var iterator = navigation.taps.makeAsyncIterator()
        let buffered = await iterator.next()
        XCTAssertEqual(buffered, latest)
    }

    // A chat is pushed, and a chat's pages are pushed over its details, so Back leads to the details and then the chat.
    // A shortcut from the chat to one of its pages pushes the details first; the details sheet this replaces opened with
    // the page already on top for the same Back order.
    func testARouteToAChatsPagePushesItOverTheChatsDetails() {
        let alex = "alex@example.org", sam = "sam@example.org", trail = "trail@rooms.example.org"
        XCTAssertEqual(ChatRoute.path([], opening: .chat(alex)), [.chat(alex)])
        XCTAssertEqual(ChatRoute.path([.chat(alex)], opening: .chat(alex)), [.chat(alex)], "the top chat is not pushed twice")
        XCTAssertEqual(ChatRoute.path([.chat(alex)], opening: .details(alex)), [.chat(alex), .details(alex)])
        XCTAssertEqual(ChatRoute.path([.chat(alex)], opening: .encryption(alex)), [.chat(alex), .details(alex), .encryption(alex)])
        XCTAssertEqual(ChatRoute.path([.chat(trail)], opening: .groupDetails(trail)), [.chat(trail), .details(trail), .groupDetails(trail)])
        XCTAssertEqual(ChatRoute.path([.chat(alex), .details(alex), .encryption(alex)], opening: .media(alex)),
                       [.chat(alex), .details(alex), .media(alex)], "the pages already over the chat give way")
        XCTAssertEqual(ChatRoute.path([.chat(sam)], opening: .encryption(alex)), [.chat(sam), .chat(alex), .details(alex), .encryption(alex)],
                       "another chat's page opens over that chat, pushed first")
        XCTAssertEqual(ChatRoute.path([], opening: .media(alex)), [.chat(alex), .details(alex), .media(alex)])
    }

    // The chat stays open under its own pages only; anything else on top, or a page over another chat, leaves it. The
    // blocking screens drop the pages and keep the chat.
    func testOnlyAChatsOwnPagesKeepItOpenUnderneath() {
        let alex = "alex@example.org", sam = "sam@example.org"
        XCTAssertEqual(ChatRoute.chatUnderPages(in: [.chat(alex), .details(alex)]), alex)
        XCTAssertEqual(ChatRoute.chatUnderPages(in: [.chat(sam), .chat(alex), .details(alex), .media(alex)]), alex)
        XCTAssertNil(ChatRoute.chatUnderPages(in: [.chat(alex)]))
        XCTAssertNil(ChatRoute.chatUnderPages(in: [.chat(alex), .media(sam)]))
        XCTAssertNil(ChatRoute.chatUnderPages(in: [.media(alex)]))
        XCTAssertNil(ChatRoute.chatUnderPages(in: [.chat(alex), .details(alex), .chat(sam)]))
        XCTAssertEqual(ChatRoute.withoutPages([.chat(sam), .chat(alex), .details(alex), .encryption(alex)]), [.chat(sam), .chat(alex)])
        XCTAssertEqual(ChatRoute.withoutPages([.chat(alex)]), [.chat(alex)])
    }

    // Covered by its details, or by a page over them, the chat stays open but is off screen, so its banners show; Back
    // on the chat hides them again.
    func testAChatsBannersShowWhileItsPagesCoverItAndHideAgainOnBack() {
        let state = ForegroundNotificationState.shared
        let saved = state.openChatID
        defer { state.openChatID = saved }
        let model = AppModel(), chat = "alex@example.org", account = "synthetic@example.org"
        let banner = ForegroundPresentation.Request(isRemote: false, categoryIdentifier: NotificationIdentity.messageCategory,
                                                    threadIdentifier: NotificationIdentity.thread(accountID: account, chatID: chat), playsSound: true,
                                                    accountScope: NotificationDestination(accountID: account, messageID: UUID().uuidString)?.accountScope)
        func shown() -> UNNotificationPresentationOptions { ForegroundPresentation.options(for: banner, accountID: account, openChatID: state.openChatID) }

        model.prepareChat(chat)
        XCTAssertEqual(shown(), [], "the chat on screen never banners")
        for page in [ChatRoute.details(chat), .media(chat)] {
            model.coverChat(ChatRoute.chatUnderPages(in: ChatRoute.path([.chat(chat)], opening: page)))
            XCTAssertEqual(shown(), [.banner, .list, .sound], "\(page) covers the chat")
            model.coverChat(ChatRoute.chatUnderPages(in: [.chat(chat)]))
            XCTAssertEqual(shown(), [], "Back on the chat after \(page)")
        }
        model.closeChat(chat)
        XCTAssertNil(state.openChatID)
    }
}
