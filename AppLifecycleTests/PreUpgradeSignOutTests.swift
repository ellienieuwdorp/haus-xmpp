import XCTest
import Foundation
import SQLite3
import MessageStore
import MessagingCore
import XMPPProtocol
@testable import HausXMPP

// Sign-out and the previous version's backup.
extension PreUpgradeSnapshotTests {
    // The backup's password record and preferences go, its push registration is turned off, and everything of the other
    // account in it stays.
    func testRestoringAfterASignOutEndsSignedOut() async throws {
        let installation = try makeInstallation(), other = "bob@example.org"
        try previousBuildData(in: installation, schema: 26)
        let locations = installation.locations, snapshots = installation.snapshots, service = locations.keychain.snapshotService
        let tokens = "\(locations.keychain.accountService).token"
        keychainAdd(locations.keychain.pushService, other, try pushRecord(other, node: "other-node"))
        locations.appDefaults.defaults.set("upload.example.org", forKey: "uploadService.\(account)")
        locations.appDefaults.defaults.set("upload.example.org", forKey: "uploadService.\(other)")
        try FileManager.default.removeItem(at: locations.accessGate)
        guard case let .ready(store) = try await snapshots.open(upgradeAllowed: true, now: now) else { return XCTFail("not ready") }
        sqlite3_close(installation.walWriter); installation.walWriter = nil
        let id = try XCTUnwrap(snapshots.manifest).id

        XCTAssertFalse(try snapshots.signOut(account, tokenService: tokens), "a saved record no tombstone covers is signed in")
        XCTAssertNotNil(try PreUpgradeSnapshot.keychainData(service: service, account: "\(id)|account"))
        try NotificationAccessGate.disable(at: locations.accessGate)
        XCTAssertTrue(try snapshots.signOut("carol@example.org", tokenService: tokens))
        XCTAssertNotNil(try PreUpgradeSnapshot.keychainData(service: service, account: "\(id)|account"), "another account's sign-out keeps it")
        XCTAssertTrue(try snapshots.signOut(account, tokenService: tokens))
        XCTAssertNil(try PreUpgradeSnapshot.keychainData(service: locations.keychain.accountService, account: "primary"))
        XCTAssertEqual(try PreUpgradeSnapshot.keychainAccounts(service: service).sorted(), ["\(id)|push|\(other)", "\(id)|push|\(account)"].sorted())

        try await store.acquireTransportOwnership()
        _ = try await snapshots.restore(store: store, now: now)
        XCTAssertNil(try PreUpgradeSnapshot.keychainData(service: locations.keychain.accountService, account: "primary"))
        XCTAssertTrue(try NotificationAccessGate.isDisabled(at: locations.accessGate))
        let restored = locations.appDefaults.defaults
        XCTAssertNil(restored.string(forKey: "lastAccount"))
        XCTAssertNil(restored.string(forKey: "uploadService.\(account)"))
        XCTAssertEqual(restored.string(forKey: "uploadService.\(other)"), "upload.example.org")
        XCTAssertEqual(restored.stringArray(forKey: SignOutCleanup.key), [account])
        let push = try XCTUnwrap(PushRegistrationState.load(accountID: account, service: locations.keychain.pushService))
        XCTAssertTrue(push.disablePending)
        XCTAssertEqual(push.journal.pending?.action, .revoke)
        XCTAssertEqual(try PreUpgradeSnapshot.keychainData(service: locations.keychain.pushService, account: other), try pushRecord(other, node: "other-node"))
    }

    // Killed once the tombstone was written: the launch erases the password and token before its upgrade takes a backup.
    // An account that signed in again, which removes the tombstone, keeps both.
    func testALaunchFinishesAnInterruptedSignOutBeforeTakingABackup() async throws {
        let installation = try makeInstallation()
        try previousBuildData(in: installation, schema: 26)
        let locations = installation.locations, snapshots = installation.snapshots, keychain = locations.keychain
        let older = try await olderBuildBackup(in: installation, generation: 26, of: 25)
        let cleanup = SignOutCleanup(defaults: locations.appDefaults.defaults), tokens = "\(keychain.accountService).token"
        addTeardownBlock { try? FastTokenKeychain.remove(account: "ellie@example.org", service: tokens) }
        keychainAdd(tokens, account, Data("token".utf8))
        cleanup.owe(account)

        try NotificationAccessGate.enable(at: locations.accessGate)
        cleanup.finishInterrupted(in: snapshots, group: locations.groupDefaults.defaults, tokenService: tokens)
        XCTAssertNotNil(try PreUpgradeSnapshot.keychainData(service: keychain.accountService, account: "primary"))
        XCTAssertNotNil(try PreUpgradeSnapshot.keychainData(service: tokens, account: account))

        try NotificationAccessGate.disable(at: locations.accessGate)
        cleanup.finishInterrupted(in: snapshots, group: locations.groupDefaults.defaults, tokenService: tokens)
        XCTAssertNil(try PreUpgradeSnapshot.keychainData(service: keychain.accountService, account: "primary"))
        XCTAssertNil(try PreUpgradeSnapshot.keychainData(service: tokens, account: account))
        XCTAssertNil(try PreUpgradeSnapshot.keychainData(service: keychain.snapshotService(generation: 26), account: "\(older)|account"))
        XCTAssertNil(locations.appDefaults.defaults.string(forKey: "lastAccount"))
        XCTAssertEqual(try PushRegistrationState.load(accountID: account, service: keychain.pushService)?.disablePending, true)

        guard case let .ready(store) = try await snapshots.open(upgradeAllowed: true, now: now) else { return XCTFail("not ready") }
        try await store.close()
        XCTAssertEqual(try XCTUnwrap(snapshots.manifest).accountRecord, false)
        XCTAssertEqual(try PreUpgradeSnapshot.keychainAccounts(service: keychain.snapshotService).filter { $0.hasSuffix("|account") }, [])
    }
}
