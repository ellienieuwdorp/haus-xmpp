import Foundation
import XMPPProtocol

extension PreUpgradeSnapshot {
    // Leaves every backup as if the account had signed out before it was taken. False, changing nothing, when the
    // account signed in again: its saved record stands without the sign-out tombstone. The password's copy goes last,
    // so a run cut short starts over.
    @discardableResult
    func signOut(_ account: String, tokenService: String = FastTokenKeychain.service) throws -> Bool {
        let keychain = locations.keychain
        if try Self.record(service: keychain.accountService, key: keychain.accountKey, belongsTo: account) {
            guard try NotificationAccessGate.isDisabled(at: locations.accessGate) else { return false }
            try Self.keychainDelete(service: keychain.accountService, account: keychain.accountKey)
        }
        try FastTokenKeychain.remove(account: account, service: tokenService)
        for generation in ([PreUpgradeHold.generation] as [Int?]) + PreUpgradeHold.olderGenerations {
            let service = keychain.snapshotService(generation: generation)
            var records: [String] = []
            for key in try Self.keychainAccounts(service: service) {
                // `<backup>|account` or `<backup>|push|<account as that build spelled it>`.
                let parts = key.split(separator: "|", maxSplits: 2).map(String.init)
                if parts.count == 2, parts[1] == "account", try Self.record(service: service, key: key, belongsTo: account) {
                    records.append(key)
                } else if parts.count == 3, parts[1] == "push", JID.normalizedBare(parts[2]) == account {
                    try Self.turnOffPush(service: service, key: key)
                }
            }
            guard !records.isEmpty else { continue }
            try signOut(account, records: records, in: locations.directory(generation: generation))
            for key in records { try Self.keychainDelete(service: service, account: key) }
        }
        try removeSavedReplies(of: account)
        return true
    }

    // A folder whose manifest cannot be read is never restored, so it stays as it is.
    private func signOut(_ account: String, records: [String], in directory: URL) throws {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
            let folder = directory.appending(path: name), saved = folder.appending(path: "snapshot.json")
            guard var manifest = try? Self.decode(Manifest.self, at: saved), records.contains("\(manifest.id)|account") else { continue }
            try Self.signOut(account, preferences: folder.appending(path: "app-defaults.plist"), domain: .app)
            try Self.signOut(account, preferences: folder.appending(path: "group-defaults.plist"), domain: .group)
            manifest.accountRecord = false
            manifest.notificationsDisabled = true
            try JSONEncoder().encode(manifest).write(to: saved, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private static func signOut(_ account: String, preferences file: URL, domain: AccountResource.Domain) throws {
        guard let data = try? Data(contentsOf: file),
              var contents = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return }
        for resource in AccountResource.allCases where resource.policy.signOut == .delete {
            guard case let .preference(domains, key) = resource.policy.location, domains.contains(domain) else { continue }
            contents[key(account)] = nil
        }
        if domain == .app {
            // The copied store still holds the rows sign-out deletes.
            let owed = contents[SignOutCleanup.key] as? [String] ?? []
            contents[SignOutCleanup.key] = owed.filter { $0 != account } + [account]
        }
        try PropertyListSerialization.data(fromPropertyList: contents, format: .binary, options: 0)
            .write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func turnOffPush(of account: String) throws {
        try Self.turnOffPush(service: locations.keychain.pushService, key: account)
    }

    // As sign-out leaves a registration: kept, owing its revocation.
    private static func turnOffPush(service: String, key: String) throws {
        guard let data = try keychainData(service: service, account: key),
              let saved = try? JSONDecoder().decode(PushRegistrationState.self, from: data),
              let off = try PushRegistrationState.turningOff(accountID: saved.accountID, saved: saved, enabled: nil), off != saved else { return }
        try keychainSet(service: service, account: key, data: JSONEncoder().encode(off))
    }

    private static func record(service: String, key: String, belongsTo account: String) throws -> Bool {
        guard let data = try keychainData(service: service, account: key),
              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let owner = record["accountID"] as? String else { return false }
        return JID.normalizedBare(owner) == account
    }
}

extension AppModel {
    // Before a store opens, so a backup taken then holds nothing of a sign-out the last run left unfinished.
    func snapshotsAfterInterruptedSignOuts(messaging: URL) throws -> PreUpgradeSnapshot {
        guard let locations = PreUpgradeSnapshot.Locations.production(messaging: messaging) else { throw CocoaError(.fileReadNoPermission) }
        let snapshots = PreUpgradeSnapshot(locations: locations)
        SignOutCleanup(defaults: preferences).finishInterrupted(in: snapshots, group: sessionDefaults)
        return snapshots
    }
}
