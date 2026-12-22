import Observation
import XCTest
import XMPPProtocol
@testable import HausXMPP

@MainActor final class NotificationSetupTests: XCTestCase {
    // The views read the switch on the model, which does not store it.
    func testThePushSwitchFollowsTheAccountFromLaunchAndTheViewsSeeItChange() async {
        let preferences = AppModel().preferences, saved = preferences.string(forKey: "lastAccount")
        let account = UUID().uuidString.lowercased() + "@example.org", owed = preferences.stringArray(forKey: SignOutCleanup.key)
        defer {
            preferences.set(owed, forKey: SignOutCleanup.key)
            preferences.set(saved, forKey: "lastAccount")
            preferences.removeObject(forKey: "pushOff." + account)
        }
        preferences.set(account, forKey: "lastAccount")
        XCTAssertTrue(AppModel().pushWanted)
        preferences.set(true, forKey: "pushOff." + account)
        let model = AppModel(), changes = Changes()
        XCTAssertFalse(model.pushWanted, "turned off before this launch")
        withObservationTracking { _ = model.pushWanted } onChange: { changes.count += 1 }
        await model.signOut()
        XCTAssertTrue(model.pushWanted, "the choice was that account's own")
        XCTAssertEqual(changes.count, 1, "the switch is drawn again")
    }

    // Apple replaced the token before its turn came: the newer one reports, and nothing failed.
    func testAReplacedTokenLeavesThePushStatusAlone() async throws {
        let model = AppModel(), setup = NotificationSetup(model: model, engine: model.engine), changes = Changes()
        let push = try XMPPPushConfiguration(serviceJID: "push.example.org", node: "synthetic-node")
        defer { XCTAssertNoThrow(try NotificationAccount.remove(fastTokenOf: "alice@example.org")) }
        try model.savePush(push, in: NotificationAccount(accountID: "alice@example.org", host: "example.org", port: 5223, domain: "example.org",
                                                         username: "alice", password: "synthetic", push: nil))
        withObservationTracking { _ = setup.pushStatus } onChange: { changes.count += 1 }
        setup.pushStatus = .on
        XCTAssertEqual(changes.count, 1, "the views draw a new status")
        PushRegistration.shared.received(Data(repeating: 0x22, count: 32))
        await setup.receivePushToken(Data(repeating: 0x11, count: 32))
        XCTAssertEqual(setup.pushStatus, .on)
    }
}

// `withObservationTracking` calls back synchronously on the mutating thread (main, here).
private final class Changes: @unchecked Sendable {
    var count = 0
}
