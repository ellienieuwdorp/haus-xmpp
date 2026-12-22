import Foundation
import MessagingCore
import Observation
import os
import UserNotifications
import XMPPProtocol

// The permission to post notifications, and the selected account's push subscription.
@MainActor @Observable final class NotificationSetup {
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private let engine: SessionEngine
    var pushStatus = PushStatus.off
    private(set) var pushWanted = true
    // Bumped by every Settings toggle, so a setup still in flight cannot enable what was just turned off.
    @ObservationIgnored private var pushIntent = 0
    // Each setup waits for the previous, so two never generate or register at once; a connection reset cancels it and
    // `signOut` joins it.
    @ObservationIgnored private var pushTask: Task<Void, Never>?
    @ObservationIgnored private var pushTokenTask: Task<Void, Never>?
    @ObservationIgnored private(set) var mayPostNotifications = false
    #if os(macOS)
    private(set) var notificationAuthorization = UNAuthorizationStatus.notDetermined
    private(set) var notificationAlertStyle = UNAlertStyle.none
    // Every caller that comes while the prompt is on screen waits for it.
    @ObservationIgnored private var permissionRequest: Task<Void, Never>?
    #endif

    init(model: AppModel, engine: SessionEngine) {
        self.model = model
        self.engine = engine
    }

    func select(account: String) {
        guard let model else { return }
        pushWanted = account.isEmpty || !model.preferences.bool(forKey: "pushOff." + account)
        pushStatus = .off
    }

    // Its transport work counts as an encryption operation, which a quiesce waits for; a permission prompt still on
    // screen does not.
    func cancel() { pushTask?.cancel() }

    // Waits for a setup in flight so its register or enable cannot land after this revocation and disable. Sign-out
    // cannot happen while the permission prompt is on screen.
    func signOut(account: String, enabled: XMPPPushConfiguration?, client: XMPPClient?, token: UUID) async {
        guard let model else { return }
        pushTask?.cancel()
        await pushTask?.value
        var turnedOff: PushRegistrationState?
        if model.testSessionID == nil {
            do {
                turnedOff = try PushRegistrationState.turningOff(accountID: account, saved: try PushRegistrationState.load(accountID: account),
                                                                 enabled: enabled)
                try turnedOff?.save()
            } catch { model.error = "Signed out locally, but remote notification cleanup still needs attention." }
        }
        if turnedOff != nil, let client, model.isConnected, engine.generation == token {
            engine.activeOperations += 1
            defer { engine.activeOperations -= 1 }
            do { try await settlePushCleanup(client: client, account: account, token: token) }
            catch {
                if engine.generation == token { model.error = "Signed out locally. Remote notification cleanup could not be confirmed." }
            }
        }
    }

    func listenForTokens() {
        let tokens = PushRegistration.unsolicitedTokens()
        pushTokenTask = Task { [weak self] in
            for await token in tokens {
                guard !Task.isCancelled else { return }
                await self?.receivePushToken(token)
            }
        }
    }

    func enableNotifications() async {
        guard let model, !model.accountID.isEmpty, model.testSessionID == nil, !model.isDemo else { return }
        setPushWanted(true, account: model.accountID)
        pushIntent += 1
        if pushStatus != .on { pushStatus = .settingUp }
        let token = engine.generation
        guard let client = engine.client, let session = model.sessionAccount, model.isConnected else {
            // The next connection finishes the setup; asked here, permission needs no prompt then.
            #if os(macOS)
            await requestNotificationPermission()
            #else
            if await Self.notificationAuthorization() == .notDetermined {
                await Self.askForAuthorization()
                refreshNotificationPermission()
            }
            #endif
            if engine.generation == token, pushWanted { pushStatus = .settingUp }
            return
        }
        startPushSetup(client: client, session: session, token: token, interactive: true)
        await pushTask?.value
    }

    #if os(macOS)
    // Callers that come while the prompt is up wait for its answer, so one sign-in shows one prompt.
    func requestNotificationPermission() async {
        guard let model, model.testSessionID == nil, !model.isDemo, !model.accountID.isEmpty else { return }
        #if DEBUG
        if MacUnobtrusive.isOn || MacDebugNotificationLog.mode != nil { return }
        #endif
        if let permissionRequest { await permissionRequest.value; return }
        let request = Task { @MainActor in
            guard await Self.notificationAuthorization() == .notDetermined else { return }
            await Self.askForAuthorization()
        }
        permissionRequest = request
        await request.value
        if permissionRequest == request { permissionRequest = nil }
        refreshNotificationPermission()
    }

    func allowNotifications() async {
        guard let model else { return }
        await requestNotificationPermission()
        await pushTask?.value
        let authorization = await Self.notificationAuthorization()
        guard PushStatus.resumesSetup(after: authorization, status: pushStatus, wanted: pushWanted, offered: PushService.isOffered),
              let client = engine.client, let session = model.sessionAccount, model.isConnected else { return }
        startPushSetup(client: client, session: session, token: engine.generation, interactive: false)
        await pushTask?.value
    }
    #endif

    // Offline or on a failure, the revocation and disable wait in the saved registration state for the next connection.
    func disableNotifications() async {
        guard let model, !model.accountID.isEmpty, model.testSessionID == nil, !model.isDemo else { return }
        let account = model.accountID
        setPushWanted(false, account: account)
        pushIntent += 1
        pushStatus = .off
        let token = engine.generation
        do {
            guard try stagePushTurnOff(account: account) else { return }
            guard let client = engine.client, model.isConnected, engine.hasTransportOwnership, model.transportWanted, !engine.quiescing,
                  engine.generation == token else { return }
            engine.activeOperations += 1
            defer { engine.activeOperations -= 1 }
            try await settlePushCleanup(client: client, account: account, token: token)
        } catch {
            if engine.generation == token, model.accountID == account { AppModel.syncLog.error("push revocation will retry on reconnect") }
        }
    }

    // Taking the subscription out of the saved account makes the extension's guard decline from then on.
    @discardableResult private func stagePushTurnOff(account: String) throws -> Bool {
        guard let model else { return false }
        let enabled = model.sessionAccount?.accountID == account ? model.sessionAccount?.push : nil
        guard let state = try PushRegistrationState.turningOff(accountID: account, saved: try PushRegistrationState.load(accountID: account),
                                                               enabled: enabled) else { return false }
        try state.save()
        if let session = model.sessionAccount, session.accountID == account, session.push != nil { try model.savePush(nil, in: session) }
        return true
    }

    // A reconnect during the permission prompt waits for the answer, then sets up without asking again.
    func startPushSetup(client: XMPPClient, session: NotificationAccount, token: UUID, interactive: Bool) {
        let previous = pushTask
        pushTask = Task { [weak self] in
            await previous?.value
            guard let self, self.engine.generation == token, !Task.isCancelled else { return }
            await self.reconcilePush(client: client, session: session, token: token, interactive: interactive)
        }
    }

    // Only a manual sign-in or a Settings tap (`interactive`) may show the permission prompt. Only the transport work
    // counts as an encryption operation, so a background transition never waits for an unanswered prompt or APNs.
    private func reconcilePush(client: XMPPClient, session: NotificationAccount, token: UUID, interactive: Bool) async {
        guard let model, model.testSessionID == nil, !model.isDemo, engine.hasTransportOwnership, model.transportWanted, !engine.quiescing,
              engine.generation == token else { return }
        let account = session.accountID, intent = pushIntent
        do {
            guard let supported = try await pushSupport(client: client, account: account, token: token, intent: intent),
                  engine.generation == token, pushIntent == intent else { return }
            guard supported else { pushStatus = .unsupported; return }
            guard try await permissionAllowsPush(client: client, account: account, token: token, intent: intent, interactive: interactive) else { return }
            if pushStatus != .on { pushStatus = .settingUp }
            let deviceToken = try await PushRegistration.request()
            refreshNotificationPermission()
            guard engine.generation == token, pushIntent == intent, pushWanted, model.transportWanted, !engine.quiescing, engine.hasTransportOwnership,
                  model.accountID == account else { return }
            engine.activeOperations += 1
            defer { engine.activeOperations -= 1 }
            let push = try await currentSubscription(client: client, account: account, token: token)
            guard engine.generation == token, pushIntent == intent, let latest = model.sessionAccount, latest.accountID == account else { return }
            // Save before enabling: an immediately arriving push can safely find its account.
            if latest.push != push { try model.savePush(push, in: latest) }
            try stagePushToken(deviceToken, account: account, configuration: push)
            try await sendPendingPushRegistration(client: client, account: account, token: token)
            guard engine.generation == token, pushIntent == intent else { return }
            try await client.enablePush(push)
            guard engine.generation == token, pushIntent == intent else { return }
            pushStatus = .on
            writePushDiagnostics(push: push, deviceToken: deviceToken)
        } catch {
            guard engine.generation == token, pushIntent == intent else { return }
            pushStatus = PushStatus.settled(after: error, wanted: pushWanted)
            AppModel.syncLog.error("push setup stopped: \(String(describing: self.pushStatus), privacy: .public)")
        }
    }

    // Settles what an earlier setup left first. Nil when push is not wanted, or the setup is no longer the current one.
    private func pushSupport(client: XMPPClient, account: String, token: UUID, intent: Int) async throws -> Bool? {
        engine.activeOperations += 1
        defer { engine.activeOperations -= 1 }
        // A build that offers no push keeps no subscription: one a run that offered it left behind is turned off.
        if !PushService.isOffered, let session = model?.sessionAccount, session.accountID == account, session.push != nil {
            try stagePushTurnOff(account: account)
        }
        try await settlePushCleanup(client: client, account: account, token: token)
        guard engine.generation == token, pushIntent == intent else { return nil }
        guard pushWanted, PushService.isOffered else { pushStatus = .off; return nil }
        return try await client.supportsPushNotifications()
    }

    // False once a missing permission stopped the setup, or another setup replaced it.
    private func permissionAllowsPush(client: XMPPClient, account: String, token: UUID, intent: Int, interactive: Bool) async throws -> Bool {
        var authorization = await Self.notificationAuthorization()
        if authorization == .notDetermined, interactive {
            if pushStatus != .on { pushStatus = .settingUp }
            #if os(macOS)
            await requestNotificationPermission()
            #else
            await Self.askForAuthorization()
            refreshNotificationPermission()
            #endif
            authorization = await Self.notificationAuthorization()
        }
        guard engine.generation == token, pushIntent == intent else { return false }
        #if os(macOS)
        let (_, alertStyle) = await Self.notificationPermission()
        guard engine.generation == token, pushIntent == intent else { return false }
        guard let stop = PushStatus.gate(for: authorization, alertStyle: alertStyle, interactive: false) else { return true }
        if let session = model?.sessionAccount, session.accountID == account, session.push != nil {
            engine.activeOperations += 1
            defer { engine.activeOperations -= 1 }
            try stagePushTurnOff(account: account)
            try await settlePushCleanup(client: client, account: account, token: token)
            guard engine.generation == token, pushIntent == intent else { return false }
        }
        #else
        guard let stop = PushStatus.gate(for: authorization, interactive: false) else { return true }
        #endif
        pushStatus = stop
        return false
    }

    // A subscription saved at another push service is disabled at the account server before a new one replaces it, so
    // the two are never enabled together.
    private func currentSubscription(client: XMPPClient, account: String, token: UUID) async throws -> XMPPPushConfiguration {
        let service = PushService.serviceJID
        let saved = try PushRegistrationState.load(accountID: account)
        // A subscription enabled before the registration journal existed lives only in the saved account.
        let enabled = saved?.configuration ?? (model?.sessionAccount?.accountID == account ? model?.sessionAccount?.push : nil)
        switch PushSubscription.plan(saved: enabled, serviceJID: service) {
        case .keep(let push):
            return push
        case .replace(let old):
            try await retire(old, client: client, account: account, journal: saved?.journal, token: token)
            fallthrough
        case .create:
            guard engine.generation == token else { throw CancellationError() }
            let push = try PushSubscription.generate(serviceJID: service)
            try PushRegistrationState(accountID: account, configuration: push, journal: PushRegistrationJournal()).save()
            return push
        }
    }

    // Best effort at the old gateway; at the account server only a transport failure stops the migration (the old
    // subscription stays saved, so the next connection repeats it).
    private func retire(_ old: XMPPPushConfiguration, client: XMPPClient, account: String, journal: PushRegistrationJournal?,
                        token: UUID) async throws {
        if var journal, journal.acknowledgedRevision > 0 || journal.pending != nil {
            if let revoke = try? journal.stageRevocation() {
                // A courtesy: the old gateway hears nothing more from this subscription either way.
                _ = try? await client.updatePushRegistration(revoke, configuration: old, environment: PushService.environment ?? .sandbox)
            }
        }
        guard engine.generation == token else { throw CancellationError() }
        do { try await client.disablePush(serviceJID: old.serviceJID, node: old.node) }
        catch where PushCleanup.disableSettles(error) { /* nothing left to disable */ }
        guard engine.generation == token, let model else { throw CancellationError() }
        if let session = model.sessionAccount, session.accountID == account, session.push == old { try model.savePush(nil, in: session) }
    }

    // Each step is stored separately and cleared only when confirmed or when `PushCleanup` says nothing is left, so a
    // failure of either leaves it for the next connection, whether or not push is wanted.
    private func settlePushCleanup(client: XMPPClient, account: String, token: UUID) async throws {
        guard let state = try PushRegistrationState.load(accountID: account) else { return }
        var failure: (any Error)?
        if state.journal.pending?.action == .revoke {
            do {
                try await sendPendingPushRegistration(client: client, account: account, token: token)
            } catch {
                let retired = state.configuration.serviceJID.lowercased() != PushService.serviceJID
                if engine.generation == token, PushCleanup.revocationSettles(error, retired: retired),
                   var latest = try PushRegistrationState.load(accountID: account), latest.configuration == state.configuration,
                   let pending = latest.journal.pending, pending.action == .revoke {
                    latest.journal.abandonPending(pending)
                    try latest.save()
                } else { failure = error }
            }
        }
        guard engine.generation == token else { throw CancellationError() }
        // The disable goes ahead even when the revocation must be retried: it is what stops the account server
        // publishing.
        if state.disablePending {
            do {
                do { try await client.disablePush(serviceJID: state.configuration.serviceJID, node: state.configuration.node) }
                catch where PushCleanup.disableSettles(error) { /* nothing left to disable */ }
                guard engine.generation == token else { throw CancellationError() }
                if var latest = try PushRegistrationState.load(accountID: account), latest.configuration == state.configuration,
                   latest.disablePending {
                    latest.disablePending = false
                    try latest.save()
                }
            } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    private func setPushWanted(_ wanted: Bool, account: String) {
        guard let model else { return }
        if wanted { model.preferences.removeObject(forKey: "pushOff." + account) } else { model.preferences.set(true, forKey: "pushOff." + account) }
        if account == model.accountID { pushWanted = wanted }
    }

    private func writePushDiagnostics(push: XMPPPushConfiguration, deviceToken: Data) {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-push-diagnostics") else { return }
        do {
            let directory = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let data = try JSONEncoder().encode(["node": push.node, "device_token": deviceToken.map { String(format: "%02x", $0) }.joined()])
            try data.write(to: directory.appending(path: "push-registration.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var privateFile = directory.appending(path: "push-registration.json")
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try privateFile.setResourceValues(values)
        } catch { /* a debugging aid: the setup goes on without it */ }
        #endif
    }

    private func stagePushToken(_ token: Data, account: String, configuration: XMPPPushConfiguration) throws {
        guard PushRegistration.isLatestToken(token) else { throw CancellationError() }
        var state = try PushRegistrationState.load(accountID: account)
            ?? PushRegistrationState(accountID: account, configuration: configuration, journal: PushRegistrationJournal())
        guard state.configuration == configuration else { throw XMPPNotificationError.invalidConfiguration }
        try state.journal.stageFreshRegistration(deviceToken: token.map { String(format: "%02x", $0) }.joined())
        try state.save()
    }

    func receivePushToken(_ deviceToken: Data) async {
        guard let model, pushWanted, let session = model.sessionAccount, let push = session.push else { return }
        let token = engine.generation, intent = pushIntent
        // A turn-off in Settings during this refresh wins: nothing below may enable or report on it.
        func current() -> Bool { engine.generation == token && pushIntent == intent && pushWanted }
        do {
            // A callback while offline still becomes durable work for this account's next authenticated connection.
            // Logout clears sessionAccount before any suspension.
            try stagePushToken(deviceToken, account: session.accountID, configuration: push)
            guard model.transportWanted, !engine.quiescing, engine.hasTransportOwnership, model.isConnected, let client = engine.client else { return }
            engine.activeOperations += 1
            defer { engine.activeOperations -= 1 }
            try await sendPendingPushRegistration(client: client, account: session.accountID, token: token)
            guard current() else { return }
            try await client.enablePush(push)
            if current() { pushStatus = .on }
        } catch is CancellationError { // a newer token or setup took over, and reports for itself
        } catch {
            if current() { pushStatus = PushStatus.after(error) }
        }
    }

    private func sendPendingPushRegistration(client: XMPPClient, account: String, token: UUID) async throws {
        guard let environment = PushService.environment else { throw XMPPNotificationError.invalidConfiguration }
        for attempt in 0..<2 {
            guard engine.generation == token, model?.accountID == account else { throw CancellationError() }
            guard let state = try PushRegistrationState.load(accountID: account), let operation = state.journal.pending else { return }
            do {
                let result = try await client.updatePushRegistration(operation, configuration: state.configuration, environment: environment,
                                                                     topic: PushService.topic)
                guard engine.generation == token, model?.accountID == account else { throw CancellationError() }
                guard var latest = try PushRegistrationState.load(accountID: account), latest.configuration == state.configuration
                else { throw CancellationError() }
                guard latest.journal.acknowledge(result, for: operation) else { throw CancellationError() }
                try latest.save()
                return
            } catch XMPPIQError.stanza(condition: "conflict") where attempt == 0 {
                let remote = try await client.pushRegistrationStatus(configuration: state.configuration)
                guard engine.generation == token, model?.accountID == account else { throw CancellationError() }
                guard var latest = try PushRegistrationState.load(accountID: account), latest.configuration == state.configuration,
                      latest.journal.pending == operation else { throw CancellationError() }
                try latest.journal.rebasePending(after: remote)
                try latest.save()
            }
        }
    }
}

extension NotificationSetup {
    func refreshNotificationPermission() {
        guard model?.postsNotificationsInThisSession == true else { return }
        Task { [weak self] in
            #if DEBUG
            // Simulator lab runs only: the lab account has no staging push, which is what normally asks.
            if ProcessInfo.processInfo.arguments.contains("-request-notification-permission") { await Self.askForAuthorization() }
            #endif
            #if os(iOS)
            let status = await Self.notificationAuthorization()
            guard let self else { return }
            self.mayPostNotifications = [.authorized, .provisional, .ephemeral].contains(status)
            #else
            let (status, alertStyle) = await Self.notificationPermission()
            guard let self, let model = self.model else { return }
            self.mayPostNotifications = [.authorized, .provisional].contains(status)
            let asked = self.notificationAuthorization != .notDetermined
            let changed = (self.notificationAuthorization, self.notificationAlertStyle) != (status, alertStyle)
            self.notificationAuthorization = status
            self.notificationAlertStyle = alertStyle
            if asked != (status != .notDetermined) { model.moveAppBadge() }
            // Banners allowed or taken away in System Settings while connected: push follows at once.
            let alertsAllowed = PushStatus.gate(for: status, alertStyle: alertStyle, interactive: false) == nil
            if changed, status != .notDetermined, self.pushWanted, PushService.isOffered,
               alertsAllowed ? self.pushStatus == .notAllowed : [.on, .settingUp].contains(self.pushStatus),
               let client = self.engine.client, let session = model.sessionAccount, model.isConnected {
                self.startPushSetup(client: client, session: session, token: self.engine.generation, interactive: false)
            }
            #if DEBUG
            if MacDebugNotificationLog.mode == .log { self.mayPostNotifications = true }
            #endif
            #endif
            // Turning it back on is picked up by the next connection.
            if status == .denied, [.on, .settingUp].contains(self.pushStatus) { self.pushStatus = .notAllowed }
        }
    }

    private static func askForAuthorization() async {
        // Whatever it answers, an error too, the caller reads the authorization next.
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }

    private nonisolated static func notificationAuthorization() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    #if os(macOS)
    private nonisolated static func notificationPermission() async -> (UNAuthorizationStatus, UNAlertStyle) {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return (settings.authorizationStatus, settings.alertStyle)
    }
    #endif

    #if DEBUG && os(macOS)
    func debugShowNotificationPermission(_ status: UNAuthorizationStatus, alertStyle: UNAlertStyle) {
        notificationAuthorization = status
        notificationAlertStyle = alertStyle
    }
    #endif
}
