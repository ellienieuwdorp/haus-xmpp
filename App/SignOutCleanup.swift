import Foundation
import MessageStore
import UserNotifications
import os
import XMPPProtocol

// The rows sign-out deletes (`AccountTable`), owed from the moment it starts until a lease holder deleted them, so a
// sign-out cut short by a background transition or a busy lease finishes at this process's next lease. Its saved
// password is owed with them.
@MainActor struct SignOutCleanup {
    struct Owed: Error {}

    nonisolated static let key = "signOutRowsOwed"
    static let log = Logger(subsystem: "haus.xmpp.ios", category: "sync")
    let defaults: UserDefaults
    // An extension run that held the lease may have posted since sign-out cleared the notifications. Sign-out's own
    // settle (no `connecting`) runs this every time; the settle before a session, once it deleted an account's rows.
    var clearNotifications: @MainActor () -> Void = {}
    var erasePassword: @MainActor (String) throws -> Void = { _ in }

    var owed: [String] { defaults.stringArray(forKey: Self.key) ?? [] }

    func owe(_ account: String) {
        guard !account.isEmpty, !owed.contains(account) else { return }
        defaults.set(owed + [account], forKey: Self.key)
    }

    // Needs `store`'s lease. True once nothing is owed or, given `connecting`, once that account is not.
    @discardableResult
    func settle(store: MessageStore, connecting: String? = nil) async -> Bool {
        var settled = Set<String>()
        for account in owed {
            do {
                try erasePassword(account)
                try await store.removeRowsAtSignOut(accountID: account)
                settled.insert(account)
            } catch {
                Self.log.error("sign-out rows stay until the next lease: \(Self.reason(error), privacy: .public)")
            }
        }
        let left = owed.filter { !settled.contains($0) }
        if left.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else {
            defaults.set(left, forKey: Self.key)
        }
        if connecting == nil || !settled.isEmpty { clearNotifications() }
        return connecting.map { !left.contains($0) } ?? left.isEmpty
    }

    // While a restore is held the preferences are the backup's; this version's kept copy is not theirs to change.
    func finishInterrupted(in snapshots: PreUpgradeSnapshot, group: UserDefaults?, tokenService: String = FastTokenKeychain.service) {
        guard !PreUpgradeHold.isHeld(groupRoot: snapshots.locations.groupRoot) else { return }
        for account in owed {
            do {
                guard try snapshots.signOut(account, tokenService: tokenService) else { continue }
                try snapshots.turnOffPush(of: account)
                guard defaults.string(forKey: "lastAccount") == account else { continue }
                AccountResource.forgetPreferencesAtSignOut(of: account, app: defaults, group: group)
            } catch {
                Self.log.error("a sign-out stays unfinished until the next lease: \(Self.reason(error), privacy: .public)")
            }
        }
    }

    static func reason(_ error: any Error) -> String {
        switch error {
        case MessageStoreError.transportOwnershipRequired: "no lease"
        case MessageStoreError.closed: "store closed"
        case MessageStoreError.replaced: "store replaced"
        default: String(describing: error)
        }
    }
}

extension AppModel {
    // After the credentials went: an enqueue authorized before that, the share sheet's too, commits before this returns.
    func finishEnqueues() async {
        do { try await store?.finishWrites() } catch {
            SignOutCleanup.log.error("a message may still be queued after sign-out: \(SignOutCleanup.reason(error), privacy: .public)")
        }
    }

    func forgetPreferences(of account: String) {
        guard accountID != account else { return }
        AccountResource.forgetPreferencesAtSignOut(of: account, app: preferences, group: sessionDefaults)
        if !accountID.isEmpty { preferences.set(accountID, forKey: "lastAccount") }
    }

    // Under the lease, both at sign-out and before a session; see `SignOutCleanup.settle`.
    @discardableResult
    func settleSignOut(_ store: MessageStore, connecting: String? = nil) async -> Bool {
        var cleanup = SignOutCleanup(defaults: preferences)
        if testSessionID == nil {
            cleanup.clearNotifications = {
                UNUserNotificationCenter.current().removeAllDeliveredNotifications()
                UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
            }
        }
        cleanup.erasePassword = { [snapshots] in try snapshots?.signOut($0) }
        return await cleanup.settle(store: store, connecting: connecting)
    }

    // Re-entering credentials keeps an existing server subscription and the sign-in pin (a server that drops SCRAM must
    // not get PLAIN by making the user retype the password); only signing out lifts them. Nothing crosses accounts.
    static func retainingSavedState(previous: NotificationAccount?, replacement: NotificationAccount) -> NotificationAccount {
        guard let previous, previous.accountID == replacement.accountID, previous.domain == replacement.domain,
              previous.username == replacement.username else { return replacement }
        let keepEndpoint = replacement.discoversEndpoint && previous.discoversEndpoint && !previous.host.isEmpty
        let endpoint = keepEndpoint ? previous : replacement
        return NotificationAccount(
            accountID: replacement.accountID, host: endpoint.host, port: endpoint.port, security: endpoint.security,
            discoversEndpoint: replacement.discoversEndpoint,
            pin: previous.pin.union(replacement.pin),
            domain: replacement.domain, username: replacement.username, password: replacement.password,
            push: replacement.push ?? previous.push)
    }
}
