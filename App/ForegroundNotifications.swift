import Foundation
import MessageStore
import MessagingCore
import os

// What the live session receives, posted by the app itself.
@MainActor final class ForegroundNotifications {
    // Mac only: catch-up banners are neither posted nor dismissed until the walk and the read-state sync are in, then go
    // once per chat; after that each candidate banners as it arrives.
    private enum CatchUpBanners { case holding, due, live }

    private weak var model: AppModel?
    private let engine: SessionEngine
    private var catchUpBanners = CatchUpBanners.holding

    init(model: AppModel, engine: SessionEngine) {
        self.model = model
        self.engine = engine
    }

    func holdCatchUpBanners() { catchUpBanners = .holding }

    func releaseCatchUpBanners() {
        guard AppModel.attention.holdsCatchUpBanners, catchUpBanners == .holding else { return }
        catchUpBanners = .due
        model?.refreshSoon(.chats)
    }

    func present(store: MessageStore, account: String) async throws {
        guard let model else { return }
        let started = ContinuousClock.now
        defer { engine.timings.add(.notify, since: started) }
        if AppModel.attention.holdsCatchUpBanners, catchUpBanners != .live {
            try await presentCaughtUpNotifications(store: store, account: account)
            return
        }
        // Mid-walk in the grace nothing is dismissed: a candidate left over is the extension's to present later.
        if engine.backgroundPhase == .grace, model.catchUp != nil { return }
        let presents = model.mayPostNotifications && model.postsNotificationsInThisSession && !model.isDemo && model.session.receives && model.catchUp == nil
            && model.sessionAccount?.accountID == account
        let posted = try await NotificationPresenter(posting: poster(account: account))
            .presentForeground(store: store, accountID: account, readingChatID: model.lifecycle.readingChat(openChatID: model.shownChatID),
                               presents: presents, blocklist: model.blocklist)
        if posted > 0 { AppModel.syncLog.notice("foreground notifications posted=\(posted, privacy: .public)") }
    }

    private func presentCaughtUpNotifications(store: MessageStore, account: String) async throws {
        guard let model, catchUpBanners == .due else { return }
        let token = engine.generation
        let presents = model.mayPostNotifications && model.postsNotificationsInThisSession && !model.isDemo && model.session.receives
            && model.sessionAccount?.accountID == account
        let posted = try await NotificationPresenter(posting: poster(account: account))
            .presentCaughtUp(store: store, accountID: account, readingChatID: model.lifecycle.readingChat(openChatID: model.shownChatID),
                             presents: presents)
        if engine.generation == token, catchUpBanners == .due { catchUpBanners = .live }
        AppModel.syncLog.notice("caught-up notifications posted=\(posted, privacy: .public)")
    }

    func poster(account: String) -> any NotificationPosting {
        let root = model?.storageRoot
        let avatarData: @Sendable (String) -> Data? = { hash in
            guard let root else { return nil }
            return AvatarStore.notificationImageData(root: root, account: account, hash: hash)
        }
        // Read as each request posts, so a presentation under way stops donating once the switch is off. UserDefaults
        // is thread-safe.
        nonisolated(unsafe) let defaults = model?.sessionDefaults
        let poster = UserNotificationPoster(donates: { ShareSuggestionSetting.isEnabled(accountID: account, defaults: defaults) },
                                            avatarData: avatarData)
        #if DEBUG && os(macOS)
        if let logged = MacDebugNotificationLog.poster(posting: poster, avatarData: avatarData) { return logged }
        #endif
        return poster
    }
}
