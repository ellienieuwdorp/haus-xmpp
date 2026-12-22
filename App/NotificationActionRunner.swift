import Foundation
import MessageStore
import MessagingCore
import OMEMO
import os
import UserNotifications
import XMPPProtocol

@MainActor private final class ActionWaitCompletion { var finished = false }

@MainActor final class NotificationActionRunner: NotificationActionEnvironment {
    private weak var model: AppModel?
    private let engine: SessionEngine
    private let notifications: ForegroundNotifications
    private(set) var session: NotificationActionSession?
    var conditions = NotificationActionConditions()
    private static let acknowledgementWait: Duration = .seconds(3)
    private static let foregroundReplyWait: Duration = .seconds(10)

    init(model: AppModel, engine: SessionEngine, notifications: ForegroundNotifications) {
        self.model = model
        self.engine = engine
        self.notifications = notifications
    }

    func perform(_ request: NotificationActionRequest, budget: NotificationActionBudget) async -> NotificationActionOutcome {
        let outcome: NotificationActionOutcome
        if case let .reply(text) = request.kind, await saveReplyForUpgrade(text, to: request.destination) { outcome = .replySavedForUpgrade }
        else { outcome = await NotificationActionHandler.perform(request, budget: budget, in: self) }
        AppModel.syncLog.notice("notification action: \(outcome.rawValue, privacy: .public)")
        return outcome
    }

    // Nothing may touch the previous version's data before its upgrade in front, so the text is kept for `queueSavedReplies`.
    private func saveReplyForUpgrade(_ text: String, to destination: NotificationDestination) async -> Bool {
        guard let model, engine.store == nil, let snapshots = model.snapshots else { return false }
        switch model.upgradeState {
        case .deferred, .waitingForLease, .preparing, .snapshotFailed: break
        default: return false
        }
        do { try snapshots.saveReply(.init(destination: destination.payload, text: text, savedAt: Date())) }
        catch { return false }
        await NotificationActionCenter.postSavedReply()
        return true
    }

    // Queued under the ID it was saved with, so a launch killed before the file was removed does not queue it twice.
    // Sending still follows the trust rules once the session is ready.
    func queueSavedReplies() async {
        guard let model, let snapshots = model.snapshots, let store = engine.store, !snapshots.savedReplies.isEmpty else { return }
        guard let account = authorizedNotificationAccount() else { return }
        let result = await snapshots.queueSavedReplies(account: account, store: store, now: Date()) { try await self.enqueueReply($0) }
        AppModel.syncLog.notice("""
            replies saved before the upgrade: \(result.queued, privacy: .public) queued, \(result.rejected, privacy: .public) rejected, \
            \(result.expired, privacy: .public) too old
            """)
        if result.expired > 0 { await NotificationActionCenter.postExpiredSavedReply() }
        else if result.rejected > 0 { await NotificationActionCenter.postRejectedReply() }
        engine.startOutbox()
    }

    // True while the action holds or is taking the lease, so the center leaves the task to expire: termination frees
    // the lock, suspension would not.
    func abort() -> Bool {
        guard let session else { return false }
        session.abort()
        return session.holdsLease || session.acquiringLease
    }

    func authorizedNotificationAccount() -> String? {
        guard let model, model.postsNotificationsInThisSession, !model.isDemo, !model.accountID.isEmpty, model.sessionAccount?.accountID == model.accountID,
              !ProcessInfo.processInfo.arguments.contains("--inspect-notification"),
              let saved = try? NotificationAccount.load(), saved.accountID == model.accountID else { return nil }
        return model.accountID
    }

    func resolveNotificationMessage(_ destination: NotificationDestination, account: String) async -> StoredMessage? {
        guard let store = engine.store else { return nil }
        return try? await destination.resolve(accountID: account, store: store)
    }

    func beginNotificationAction(account: String, chatID: String, budget: NotificationActionBudget) async -> Bool {
        // The saved record, not the session's: that one may hold a mistyped password.
        guard let model, let store = engine.store, let encryption = engine.encryption, let credentials = try? conditions.credentials(),
              credentials.accountID == account else { return false }
        // In front (or still holding the live session while the scene goes): the app's own connection does the work.
        if !conditions.isInBackground() || (model.transportWanted && !engine.quiescing && engine.hasTransportOwnership) {
            self.session = NotificationActionSession(account: account, isForeground: true, budget: budget)
            return true
        }
        let session = NotificationActionSession(account: account, isForeground: false, budget: budget)
        self.session = session
        // Measured from the delegate callback: a slow start or a queued action ahead of this one used part of it.
        session.watchdog = Task { [weak session] in
            try await Task.sleep(until: budget.deadline, clock: .continuous)
            session?.abort()
        }
        // A quiesce in flight ends first, and a return to the foreground waits for this. Past `waitEnd` only local work is left.
        let waitEnd = budget.leaseDeadline(from: .now)
        let (gate, release) = AsyncStream<Void>.makeStream()
        session.releaseLifecycle = release
        let previous = model.holdLifecycle(until: gate)
        guard await Self.finishes(previous, by: waitEnd), !session.isOver else { return true }
        // Without the lease (the extension is syncing) the action still reads and queues locally; nothing is sent.
        guard (try? await acquireActionLease(store, session: session, until: waitEnd)) != nil else { return true }
        guard !session.isOver else { return true }
        await connect(session, for: chatID, with: credentials, store: store, encryption: encryption)
        return true
    }

    private func connect(_ session: NotificationActionSession, for chatID: String, with credentials: NotificationAccount, store: MessageStore,
                         encryption: OMEMOService) async {
        guard let model else { return }
        let account = session.account
        do {
            try await store.recoverInterruptedSubmissions(accountID: account)
            let client = try await NotificationActionConnection.client(
                persistence: StreamPersistence(store: store, accountID: account, encryption: encryption),
                resource: SharedSession.resource(accountID: account, defaults: model.sessionDefaults), profiles: model.serverProfiles.streams,
                sasl2: model.signInConfiguration(account, carbons: false), availability: model.awayAvailability)
            session.client = client
            // From here an abort closes this client; one that came before it was set is honoured here.
            guard !session.isOver else { throw CancellationError() }
            // Everything that arrives meanwhile is persisted exactly as the extension would, and acknowledged.
            let processor = InboundProcessor(encryption: encryption, client: client, account: account)
            session.consumer = Task {
                for await event in client.events {
                    if case .state(.disconnected) = event { break }
                    model.returnedToAction(try? await processor.process(event))
                }
            }
            try await NotificationActionConnection.signIn(client, with: credentials, rejectedPasswords: model.rejectedPasswords)
            let resumed = await client.sessionResumed
            AppModel.syncLog.notice("notification action online resumed=\(resumed, privacy: .public)")
            guard !session.isOver else { throw CancellationError() }
            // An identity mismatch fails closed before anything can be sealed.
            try await encryption.initialize(account: account, transport: client)
            if model.isGroup(chatID) {
                let nickname = model.preferences.string(forKey: "groupNickname.\(account).\(chatID)") ?? String(account.prefix { $0 != "@" })
                // The drain sends only to joined rooms.
                if await BackgroundSession.join(chatID, nickname: nickname, client: client,
                                                within: session.budget.remaining(at: .now, atMost: .seconds(3))) {
                    session.joinedRooms.insert(chatID)
                }
            }
            guard !session.isOver else { throw CancellationError() }
            session.ready = true
            // A fresh bind lost the hibernated session's push registration and room occupancy: restore both, or pushes
            // for this account stop. `endNotificationAction` waits for them within the budget.
            if !resumed {
                let push = model.pushWanted ? PushRegistrationState.sessionSubscription(saved: credentials.push,
                                                                                   state: try? PushRegistrationState.load(accountID: account)) : nil
                let limit = session.budget.remaining(at: .now, atMost: .seconds(5))
                session.restoration = Task {
                    async let enabled: Void = BackgroundSession.enablePush(push, client: client)
                    await BackgroundSession.joinRooms(account: account, client: client, encryption: encryption, store: store,
                                                      skipping: [chatID], within: limit)
                    await enabled
                }
            }
        } catch {
            AppModel.syncLog.notice("notification action offline: \(ConnectionSetup.detail(error), privacy: .public)")
        }
    }

    // `holdsLease` is set in the main-actor turn the acquisition returns in, so expiry never ends the task over a held lock.
    private func acquireActionLease(_ store: MessageStore, session: NotificationActionSession, until end: ContinuousClock.Instant) async throws {
        while true {
            // A transfer or restore holds this same store's lease, so acquiring would succeed beside it.
            guard !session.isOver, model?.restoringData == false else { throw CancellationError() }
            session.acquiringLease = true
            do {
                try await store.acquireTransportOwnership()
                session.holdsLease = true
                session.acquiringLease = false
                return
            } catch MessageStoreError.transportOwnedElsewhere {
                session.acquiringLease = false
                guard ContinuousClock.now + .milliseconds(250) <= end else { throw MessageStoreError.transportOwnedElsewhere }
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                session.acquiringLease = false
                throw error
            }
        }
    }

    private static func finishes(_ task: Task<Void, Never>?, by deadline: ContinuousClock.Instant) async -> Bool {
        guard let task else { return true }
        // Awaiting a task's value ignores cancellation, so the race is polled rather than put in a task group.
        let completion = ActionWaitCompletion()
        Task { @MainActor in await task.value; completion.finished = true }
        while !completion.finished, ContinuousClock.now < deadline { guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { break } }
        return completion.finished
    }

    func markNotificationMessageRead(_ message: StoredMessage) async throws {
        guard let model, let store = engine.store else { throw MessageStoreError.closed }
        let account = message.accountID
        if try await store.markRead(accountID: account, chatID: message.chatID, throughMessageID: message.id) { await model.refresh(.chats) }
        // The store checks the read-receipts switch for the marker; the pointer and XEP-0490 do not depend on it.
        _ = try? await engine.encryption?.queueReceipt(account: account, chatID: message.chatID, messageID: message.id, kind: .marker)
        if session?.isForeground == true { model.publishReadState(); engine.startOutbox() }
    }

    func clearReadNotifications(for message: StoredMessage) async {
        await DeliveredNotificationCleaner.removeMessages(accountID: message.accountID, messageIDs: [message.id])
        // What it misses goes with the next read, which clears every read message's notification.
        if let store = engine.store { try? await DeliveredNotificationCleaner.removeRead(accountID: message.accountID, store: store) }
    }

    // Only the drain seals the queued row. A plain answer in the chat, not an XEP-0461 reply.
    func enqueueNotificationReply(_ text: String, to message: StoredMessage) async throws -> String {
        let reply = NotificationActionHandler.replyMessage(text, id: UUID().uuidString, to: message)
        try await enqueueReply(reply)
        model?.donateSend(to: reply.chatID)
        return reply.id
    }

    private func enqueueReply(_ reply: StoredMessage) async throws {
        guard let model, let store = engine.store else { throw MessageStoreError.closed }
        let chatID = reply.chatID
        guard model.isGroup(chatID) || !model.isLabAccount || chatID.hasSuffix("@" + model.accountDomain) else { throw MessageStoreError.invalidValue }
        try XMPPClient.validateMessage(to: chatID, body: reply.body, id: reply.id, reply: nil)
        try await store.enqueueOutgoing(reply)
        await model.refresh()
        if session?.isForeground == true { engine.startOutbox() }
    }

    func deliverNotificationReply(_ messageID: String, account: String) async -> ReplyDelivery {
        guard let store = engine.store, let session else { return .held }
        if session.isForeground {
            // Until the reply left the queue, a later pass held it there for a decision, or the session never got ready.
            let before = engine.drainPasses
            engine.startOutbox()
            let clock = ContinuousClock(), deadline = clock.now + session.budget.remaining(at: clock.now, atMost: Self.foregroundReplyWait)
            while clock.now < deadline {
                if let state = try? await store.message(accountID: account, messageID: messageID)?.transportState, state != .queued { break }
                if engine.drainPasses > before, engine.drainTask == nil, !engine.outboxRequested { break }
                guard (try? await Task.sleep(for: .milliseconds(200))) != nil else { break }
            }
        } else {
            await flushBackgroundAction(session)
        }
        return await replyDelivery(messageID, account: account, session: session)
    }

    // Written but unacknowledged counts as sent, cancelled too: the archive reconciles it. Queued (held) and failed do not.
    private func replyDelivery(_ messageID: String, account: String, session: NotificationActionSession) async -> ReplyDelivery {
        guard let store = engine.store else { return .held }
        let clock = ContinuousClock(), deadline = clock.now + session.budget.remaining(at: clock.now, atMost: Self.acknowledgementWait)
        while true {
            switch try? await store.message(accountID: account, messageID: messageID)?.transportState {
            case .serverAccepted?: return .sent
            case .submitting?, .unconfirmed?: if session.isOver || clock.now >= deadline { return .sent }
            default: return .held
            }
            guard (try? await Task.sleep(for: .milliseconds(200))) != nil else { return .sent }
        }
    }

    func flushNotificationAction(account: String) async {
        guard let session, !session.isForeground else { return }
        await flushBackgroundAction(session)
    }

    private func flushBackgroundAction(_ session: NotificationActionSession) async {
        guard session.ready, !session.isOver, let client = session.client, let store = engine.store, let encryption = engine.encryption,
              let outboxSender = engine.outboxSender else { return }
        // What is not published stays pending for the next connection.
        _ = try? await ReadSync(store: store).exchange(account: session.account, client: client, encryption: encryption,
                                                       timeout: session.budget.remaining(at: .now, atMost: .seconds(3)))
        let drain = OutboxDrain(account: session.account, client: client, encryption: encryption, store: store,
                                sender: outboxSender, joinedGroups: session.joinedRooms)
        do { _ = try await drain.run(OutboxDrain.Hooks(failed: { [weak model] in $0.first.map { model?.showFailure($0) } })) }
        catch { AppModel.syncLog.notice("notification action outbox: \(ConnectionSetup.detail(error), privacy: .public)") }
    }

    func reportNotificationReply(failed: Bool, for message: StoredMessage) async {
        guard let model else { return }
        let account = message.accountID
        let identifier = NotificationIdentity.replyFailure(accountID: account, chatID: message.chatID)
        let center = UNUserNotificationCenter.current()
        guard failed else { center.removeDeliveredNotifications(withIdentifiers: [identifier]); return }
        guard let destination = NotificationDestination(accountID: account, messageID: message.id) else { return }
        let content = UNMutableNotificationContent()
        content.title = model.notificationPreviewsEnabled ? model.chats.first { $0.id == message.chatID }?.displayTitle ?? "" : ""
        content.body = NotificationActionCopy.replyFailed
        content.threadIdentifier = NotificationIdentity.thread(accountID: account, chatID: message.chatID)
        content.categoryIdentifier = NotificationIdentity.noticeCategory
        content.userInfo = [NotificationNavigation.replyFailureKey: destination.payload]
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        #if DEBUG && os(macOS)
        guard MacDebugNotificationLog.shouldPost(notice: request) else { return }
        #endif
        // Best effort, as every local notice is.
        try? await center.add(request)
    }

    func endNotificationAction() async {
        // `session` stays set until the lease is back, so an expiring background task sees that it is held.
        guard let session else { return }
        session.watchdog?.cancel()
        await session.restoration?.value
        if let client = session.client { await client.disconnectAndWait() }
        session.consumer?.cancel()
        await session.consumer?.value
        // In the background the extension needs the lease back; a foreground session that took it meanwhile keeps it.
        if session.holdsLease, !engine.hasTransportOwnership, let store = engine.store {
            if session.client != nil { await presentActionArrivals(store: store, session: session) }
            await engine.releaseLease(store)
        }
        session.holdsLease = false
        self.session = nil
        session.releaseLifecycle?.finish()
        await model?.refresh()
        await model?.withdrawUnsentNoticeIfSent()
    }

    // The server pushed nothing for what this connection received: it alerts here, as the extension would, claims included.
    private func presentActionArrivals(store: MessageStore, session: NotificationActionSession) async {
        guard let model, authorizedNotificationAccount() == session.account else { return }
        let presenter = NotificationPresenter(posting: notifications.poster(account: session.account),
                                              addTimeout: .seconds(2), cleanupTimeout: .seconds(1))
        let account = session.account, progress = NotificationRunProgress()
        let timeout = session.budget.presentationTimeout(at: .now)
        guard timeout > .zero else { return }
        let blocked = BlockedAddresses.load(accountID: account, defaults: model.sessionDefaults)
        let presentation = Task { try await presenter.present(store: store, accountID: account, progress: progress, blocklist: blocked) }
        // Cancelled once the presentation has ended, when cancelling that changes nothing.
        let watchdog = Task { try? await Task.sleep(for: timeout); presentation.cancel() }
        _ = await presentation.result
        watchdog.cancel()
        if progress.report.posted > 0 { AppModel.syncLog.notice("notification action presented=\(progress.report.posted, privacy: .public)") }
    }
}
