import Foundation
import XCTest
import MessageStore
@testable import XMPPProtocol
@testable import OMEMO

// What the server answers about one owner's list or one device's keys.
private actor Answers {
    private(set) var epoch = XMPPDeviceEpoch(session: UUID(), changes: 0, notified: [])
    private var withoutList: Set<String> = []
    private var failures: [UInt32: any Error] = [:]
    private var refusals: [String: String] = [:]
    private var listFailures: [String: any Error] = [:]

    func reconnect() { epoch = XMPPDeviceEpoch(session: UUID(), changes: 0, notified: []) }
    func change() { epoch = XMPPDeviceEpoch(session: epoch.session, changes: epoch.changes + 1, notified: []) }
    // The other version's list stays published.
    func setListMissing(_ missing: Bool, of owner: String, _ profile: XMPPOMEMOProfile = .modern) {
        let key = AccountEncryptionState.listKey(owner, profile)
        if missing { withoutList.insert(key) } else { withoutList.remove(key) }
        change()
    }
    // Both versions' lists.
    func refuseLists(of owner: String, _ condition: String?) { refusals[owner] = condition; change() }
    func failList(of owner: String, _ profile: XMPPOMEMOProfile, _ error: (any Error)?) {
        listFailures[AccountEncryptionState.listKey(owner, profile)] = error
        change()
    }
    func fail(_ device: UInt32, _ error: (any Error)?) { failures[device] = error; change() }
    func hasList(_ owner: String, _ profile: XMPPOMEMOProfile) throws -> Bool {
        if let condition = refusals[owner] { throw XMPPIQError.stanza(condition: condition) }
        if let error = listFailures[AccountEncryptionState.listKey(owner, profile)] { throw error }
        return !withoutList.contains(AccountEncryptionState.listKey(owner, profile))
    }
    func check(_ device: UInt32) throws { if let error = failures[device] { throw error } }
}

private struct AnsweringTransport: OMEMOGroupTransport, WrapsTestTransport {
    let base: TestTransport
    let answers = Answers()
    var members: [String] = []
    func refreshGroupRoom(_ room: String) throws -> XMPPGroupRoomSnapshot {
        try XMPPGroupRoomSnapshot(room: room, members: members, revision: 1, joined: true)
    }
    func omemoDeviceEpoch() async -> XMPPDeviceEpoch? { await answers.epoch }
    func publishedOMEMODevices(for jid: String, profile: XMPPOMEMOProfile) async throws -> [UInt32]? {
        try await answers.hasList(jid, profile) ? try await base.fetchOMEMODevices(for: jid, profile: profile) : nil
    }
    func fetchOMEMODevices(for jid: String, profile: XMPPOMEMOProfile) async throws -> [UInt32] {
        try await publishedOMEMODevices(for: jid, profile: profile) ?? []
    }
    func fetchOMEMOBundle(for jid: String, deviceID: UInt32, profile: XMPPOMEMOProfile) async throws -> XMPPOMEMOBundle {
        try await answers.check(deviceID)
        return try await base.fetchOMEMOBundle(for: jid, deviceID: deviceID, profile: profile)
    }
    func publishOMEMODevices(_ devices: [UInt32], profile: XMPPOMEMOProfile) async throws { try await base.publishOMEMODevices(devices, profile: profile) }
    func publishOMEMOBundle(_ bundle: XMPPOMEMOBundle) async throws { try await base.publishOMEMOBundle(bundle) }
}

@MainActor final class DeviceAnswerTests: XCTestCase {
    private func fixture(_ profile: XMPPOMEMOProfile) async throws -> (ServiceFixture, AnsweringTransport) {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(profile)
        return (f, AnsweringTransport(base: f.aTransport, members: [f.alice, f.bob]))
    }

    private func bobDevices(_ f: ServiceFixture) async throws -> [EncryptionDevice] {
        try await f.a.overview(account: f.alice, peer: f.bob).devices.filter { $0.jid == f.bob }
    }

    private func recipients(_ f: ServiceFixture, _ transport: AnsweringTransport) async throws -> [UInt32]? {
        let message = try await f.queue()
        guard try await f.a.prepareAvailableMessages(account: f.alice, transport: transport).messageIDs.contains(message.id) else { return nil }
        return try await f.a.outgoingEnvelope(account: f.alice, messageID: message.id).keys.map(\.deviceID)
    }

    // Some servers answer alike for an account without keys and for no account at all.
    func testAFirstMessageToAnAddressWithoutKeysWaitsForThem() async throws {
        let (f, transport) = try await fixture(.modern)
        let carol = "carol@localhost"
        for profile in XMPPOMEMOProfile.allCases { await transport.answers.setListMissing(true, of: carol, profile) }
        try await f.aStore.upsertChat(accountID: f.alice, chatID: carol, title: "Carol")
        _ = try await f.aStore.enqueueOutgoing(StoredMessage(id: "first", accountID: f.alice, chatID: carol, senderID: f.alice, body: "Hi", isOutgoing: true))
        let pass = try await f.a.prepareAvailableMessages(account: f.alice, transport: transport)
        XCTAssertEqual(pass.blockedChats, [carol: OMEMOError.noDevices.errorDescription])
        XCTAssertTrue(pass.failed.isEmpty)
        let waiting = try await f.aStore.queuedOutgoing(accountID: f.alice)
        XCTAssertEqual(waiting.map(\.id), ["first"])
    }

    func testAMissingListHoldsMessagesAndOnlyASecondConnectionRetiresTheDevices() async throws {
        for profile in XMPPOMEMOProfile.allCases {
            let (f, transport) = try await fixture(profile)
            let bob = try await bobDevices(f)
            XCTAssertEqual(bob.map(\.active), [true])
            await transport.answers.setListMissing(true, of: f.bob, profile)
            let held = try await f.queue()
            for _ in 0..<2 {
                let pass = try await f.a.prepareAvailableMessages(account: f.alice, transport: transport)
                XCTAssertTrue(pass.messageIDs.isEmpty)
                XCTAssertEqual(pass.blockedChats[f.bob], OMEMOError.noDevices.errorDescription)
                await transport.answers.change()
            }
            var stored = try await bobDevices(f)
            XCTAssertEqual(stored, bob)
            // The list is back: the message goes out under the trust decided before.
            await transport.answers.setListMissing(false, of: f.bob, profile)
            let released = try await f.a.prepareAvailableMessages(account: f.alice, transport: transport)
            XCTAssertEqual(released.messageIDs, [held.id])

            for version in XMPPOMEMOProfile.allCases { await transport.answers.setListMissing(true, of: f.bob, version) }
            _ = try await f.a.refreshDevices(account: f.alice, peer: f.bob, transport: transport)
            await transport.answers.reconnect()
            _ = try await f.a.refreshDevices(account: f.alice, peer: f.bob, transport: transport)
            stored = try await bobDevices(f)
            XCTAssertEqual(stored.map(\.active), [false])
            let afterwards = try await recipients(f, transport)
            XCTAssertNil(afterwards)
        }
    }

    func testOnlyARecipientNoServerAcceptsFailsItsMessages() async throws {
        let (f, transport) = try await fixture(.modern)
        // An answer that may change, or about our own list, says nothing about the recipient.
        for (owner, condition) in [(f.bob, "remote-server-timeout"), (f.alice, "service-unavailable")] {
            await transport.answers.refuseLists(of: owner, condition)
            let held = try await f.queue()
            let pass = try await f.a.prepareAvailableMessages(account: f.alice, transport: transport)
            XCTAssertTrue(pass.failed.isEmpty)
            let state = try await f.aStore.message(accountID: f.alice, messageID: held.id)?.transportState
            XCTAssertEqual(state, .queued)
            await transport.answers.refuseLists(of: owner, nil)
            _ = try await f.a.prepareAvailableMessages(account: f.alice, transport: transport)
        }
        let queued = try await f.aStore.queuedOutgoing(accountID: f.alice).map(\.id)
        await transport.answers.refuseLists(of: f.bob, "remote-server-not-found")
        let pass = try await f.a.prepareAvailableMessages(account: f.alice, transport: transport)
        XCTAssertEqual(pass.failed.compactMap(\.messageID), queued)
        XCTAssertTrue(pass.messageIDs.isEmpty)
        let failed = try await f.aStore.message(accountID: f.alice, messageID: queued[0])
        XCTAssertEqual(failed?.transportState, .failed)
        XCTAssertEqual(failed?.rejection, "remote-server-not-found")
    }

    func testAPublishedEmptyListRetiresTheDevicesAtOnce() async throws {
        let (f, transport) = try await fixture(.modern)
        for profile in XMPPOMEMOProfile.allCases { await f.server.publish(f.bob, [], profile) }
        _ = try await f.a.refreshDevices(account: f.alice, peer: f.bob, transport: transport)
        let stored = try await bobDevices(f)
        XCTAssertEqual(stored.map(\.active), [false])
    }

    // Neither a list that fails, is gone on one connection or is emptied alone, nor keys that do not come back, moves a
    // chat: into OMEMO 2 past a device that reads only legacy OMEMO, or out of it.
    func testAnAnswerThatDidNotComeNeverChangesTheVersion() async throws {
        for legacyOnly in [false, true] {
            let (f, transport) = try await fixture(.modern)
            let id = try await bobDevices(f)[0].deviceID
            let other = legacyOnly ? try await f.addLegacyOnlyDevice(of: f.bob).id : id
            func version() async throws -> XMPPOMEMOProfile? {
                _ = try? await f.a.refreshDevices(account: f.alice, peer: f.bob, transport: transport)
                return try await f.a.overview(account: f.alice, peer: f.bob).profile
            }
            let expected: XMPPOMEMOProfile = legacyOnly ? .legacy : .modern
            var seen = try await version()
            XCTAssertEqual(seen, expected)
            for profile in XMPPOMEMOProfile.allCases {
                await transport.answers.setListMissing(true, of: f.bob, profile)
                seen = try await version()
                XCTAssertEqual(seen, expected, "no \(profile) list")
                await transport.answers.setListMissing(false, of: f.bob, profile)
                await transport.answers.failList(of: f.bob, profile, XMPPClientError.timedOut)
                seen = try await version()
                XCTAssertEqual(seen, expected, "\(profile) list timed out")
                await transport.answers.failList(of: f.bob, profile, nil)
                let listed = await f.server.devices(f.bob, profile)
                await f.server.publish(f.bob, [], profile)
                seen = try await version()
                XCTAssertEqual(seen, expected, "empty \(profile) list")
                await f.server.publish(f.bob, listed, profile)
                seen = try await version()
                XCTAssertEqual(seen, expected)
            }
            await transport.answers.fail(other, XMPPClientError.timedOut)
            seen = try await version()
            XCTAssertEqual(seen, expected, "keys timed out")
        }
    }

    // It may read nothing but legacy OMEMO, so an OMEMO 2 chat waits to learn that.
    func testANewLegacyDeviceWhoseKeysDoNotComeHoldsAChatInOMEMO2() async throws {
        let (f, transport) = try await fixture(.modern)
        let added = try await f.addLegacyOnlyDevice(of: f.bob)
        await transport.answers.fail(added.id, XMPPClientError.timedOut)
        var keys = try await recipients(f, transport)
        XCTAssertNil(keys)
        await transport.answers.fail(added.id, nil)
        keys = try await recipients(f, transport)
        XCTAssertEqual(keys?.contains(added.id), true)
    }

    func testAnUnreadableLegacyListHoldsAChatInOMEMO2ThatItMayTakeToLegacy() async throws {
        let malformed: any Error = XMPPIQError.malformedResponse
        for error: any Error in [XMPPClientError.timedOut, XMPPIQError.stanza(condition: "internal-server-error"), malformed] {
            let (f, transport) = try await fixture(.modern)
            _ = try await f.a.refreshDevices(account: f.alice, peer: f.bob, transport: transport)
            let added = try await f.addLegacyOnlyDevice(of: f.bob)
            await transport.answers.failList(of: f.bob, .legacy, error)
            var keys = try await recipients(f, transport)
            XCTAssertNil(keys, "\(error)")
            await transport.answers.failList(of: f.bob, .legacy, nil)
            keys = try await recipients(f, transport)
            XCTAssertEqual(keys?.contains(added.id), true, "\(error)")
        }
        let (f, transport) = try await fixture(.modern)
        await transport.answers.failList(of: f.bob, .legacy, XMPPIQError.stanza(condition: "forbidden"))
        var keys = try await recipients(f, transport)
        XCTAssertNotNil(keys, "a refusal is an answer")
        await transport.answers.failList(of: f.bob, .legacy, nil)
        _ = try await f.a.refreshDevices(account: f.alice, peer: f.bob, transport: transport)

        // Gone, it holds the chat until a second connection finds none either.
        await transport.answers.setListMissing(true, of: f.bob, .legacy)
        keys = try await recipients(f, transport)
        XCTAssertNil(keys)
        await transport.answers.reconnect()
        keys = try await recipients(f, transport)
        XCTAssertNotNil(keys)
        await transport.answers.reconnect()
        keys = try await recipients(f, transport)
        XCTAssertNotNil(keys, "nobody there is known to use legacy OMEMO")
    }

    // The contact's list or the account's own: a chat already in legacy OMEMO has nothing to learn from it.
    func testAMissingLegacyListHoldsOnlyChatsInOMEMO2AndNamesItsServer() async throws {
        for own in [false, true] {
            let (f, transport) = try await fixture(.modern)
            _ = try await f.addSecondAliceDevice()
            _ = try await f.a.refreshDevices(account: f.alice, peer: f.bob, transport: transport)
            let carol = "carol@localhost"
            _ = try await f.addLegacyOnlyDevice(of: carol)
            try await f.aStore.upsertChat(accountID: f.alice, chatID: carol, title: "Carol")
            _ = try await f.a.refreshDevices(account: f.alice, peer: carol, transport: transport)
            await transport.answers.setListMissing(true, of: own ? f.alice : f.bob, .legacy)
            _ = try await f.queue()
            _ = try await f.aStore.enqueueOutgoing(StoredMessage(id: "carol", accountID: f.alice, chatID: carol, senderID: f.alice, body: "Hi",
                                                                 isOutgoing: true))
            let pass = try await f.a.prepareAvailableMessages(account: f.alice, transport: transport)
            XCTAssertEqual(pass.blockedChats, [f.bob: "Messages wait until \(own ? "your" : "their") server answers."])
            XCTAssertEqual(pass.messageIDs, ["carol"])
        }
    }

    func testAnEmptiedOwnListNeverChangesAChatsVersion() async throws {
        let (f, transport) = try await fixture(.modern)
        _ = try await f.addSecondAliceDevice()
        await f.server.publish(f.alice, [], .modern)
        let own = try await f.a.refreshOwnDevices(account: f.alice, transport: transport)
        XCTAssertTrue(own.contains { $0.profile == .modern } && own.filter { $0.profile == .modern }.allSatisfy(\.active))
        _ = try await recipients(f, transport)
        let version = try await f.a.overview(account: f.alice, peer: f.bob).profile
        XCTAssertEqual(version, .modern)
    }

    func testAMissingOwnListNeverDropsAnotherOwnDevice() async throws {
        let (f, transport) = try await fixture(.modern)
        let second = try await f.addSecondAliceDevice()
        let secondID = try await second.service.localIdentity(account: f.alice, profile: .modern).deviceID
        await transport.answers.setListMissing(true, of: f.alice)
        _ = try await f.a.refreshOwnDevices(account: f.alice, transport: transport)
        let keys = try await recipients(f, transport)
        XCTAssertEqual(keys?.contains(secondID), true)
    }

    // The devices screen and the extensions refresh beside the send path, whose own earlier answer found every key.
    func testAHoldLeftByAnotherRefreshIsAskedAgainBySends() async throws {
        let (f, transport) = try await fixture(.modern)
        await f.a.useDeviceClock { .zero }
        let second = try await f.addSecondAliceDevice()
        let secondID = try await second.service.localIdentity(account: f.alice, profile: .modern).deviceID
        _ = try await f.a.refreshDevices(account: f.alice, peer: f.bob, transport: transport)
        let unanswered = AnsweringTransport(base: f.aTransport)
        await unanswered.answers.fail(secondID, XMPPClientError.timedOut)
        _ = try await f.a.refreshOwnDevices(account: f.alice, transport: unanswered)
        let keys = try await recipients(f, transport)
        XCTAssertEqual(keys?.contains(secondID), true)
    }

    func testAGroupWaitsForAMembersListButNotForTheAccountsOwn() async throws {
        let (f, transport) = try await fixture(.modern)
        let room = "private@conference.localhost"
        try await f.aStore.upsertChat(accountID: f.alice, chatID: room, title: "Private group")
        _ = try await f.aStore.enqueueOutgoing(StoredMessage(id: "group", accountID: f.alice, chatID: room, senderID: f.alice, body: "Hi", isOutgoing: true))
        await transport.answers.setListMissing(true, of: f.alice)
        await transport.answers.setListMissing(true, of: f.bob)
        do { try await f.a.prepareGroupMessage(account: f.alice, messageID: "group", room: room, transport: transport); XCTFail("Sealed without a list") }
        catch { XCTAssertEqual(error as? OMEMOError, .membersWithoutKeys([f.bob])) }
        await transport.answers.setListMissing(false, of: f.bob)
        try await f.a.prepareGroupMessage(account: f.alice, messageID: "group", room: room, transport: transport)
    }

    func testOneDevicesKeysFailForThatDeviceOnly() async throws {
        let timeout = XMPPClientError.timedOut
        let busy = XMPPIQError.stanza(condition: "resource-constraint"), refused = XMPPIQError.stanza(condition: "forbidden")
        for profile in XMPPOMEMOProfile.allCases {
            let (f, transport) = try await fixture(profile)
            let bob = try await bobDevices(f)[0].deviceID
            // Accepted but never written to: a first message needs its current keys.
            await transport.answers.fail(bob, timeout)
            var keys = try await recipients(f, transport)
            XCTAssertNil(keys)
            await transport.answers.fail(bob, nil)
            keys = try await recipients(f, transport)
            XCTAssertEqual(keys, [bob])
            // With a session it keeps receiving, whatever the lookup says.
            for error: any Error in [timeout, busy, refused] {
                await transport.answers.fail(bob, error)
                keys = try await recipients(f, transport)
                XCTAssertEqual(keys, [bob], "\(error)")
            }
            await transport.answers.fail(bob, nil)

            // A device never seen before is skipped once its keys are refused, and waited for while they are unanswered.
            await f.server.publish(f.bob, [bob, 4_242], profile)
            await transport.answers.fail(4_242, refused)
            keys = try await recipients(f, transport)
            XCTAssertEqual(keys, [bob])
            // The server can also return item-not-found for the listed device.
            for failure: XMPPIQError? in [refused, nil] {
                await transport.answers.fail(4_242, failure)
                let overview = try await f.a.refreshDevices(account: f.alice, peer: f.bob, transport: transport)
                XCTAssertEqual(overview.unavailableDevices, [f.bob: 1])
                XCTAssertEqual(overview.devices.filter { $0.jid == f.bob && $0.active }.map(\.deviceID), [bob])
                XCTAssertFalse(overview.devices.contains { $0.deviceID == 4_242 })
            }
            for error: any Error in [timeout, busy] {
                await transport.answers.fail(4_242, error)
                keys = try await recipients(f, transport)
                XCTAssertNil(keys, "\(error)")
                // Only sealing waits: the refresh keeps what it learnt about the other devices.
                let waiting = try await f.a.refreshDevices(account: f.alice, peer: f.bob, transport: transport)
                XCTAssertEqual(waiting.devices.filter { $0.jid == f.bob && $0.active }.map(\.deviceID), [bob])
            }
        }
    }

    func testMalformedSignedBundleDoesNotReplaceReviewedFingerprint() async throws {
        let (f, transport) = try await fixture(.modern)
        let devices = try await bobDevices(f)
        let bundle = try await f.server.bundle(f.bob, devices[0].deviceID, .modern)
        var signature = bundle.signedPreKeySignature
        signature[0] ^= 1
        await f.server.publish(f.bob, XMPPOMEMOBundle(profile: .modern, deviceID: bundle.deviceID, identityKey: bundle.identityKey,
                                                      signedPreKeyID: bundle.signedPreKeyID, signedPreKey: bundle.signedPreKey,
                                                      signedPreKeySignature: signature, preKeys: bundle.preKeys))
        _ = try await f.a.refreshDevices(account: f.alice, peer: f.bob, transport: transport)
        let (_, state) = try await f.a.load(f.alice)
        XCTAssertEqual(state.devices.filter { $0.jid == f.bob && $0.profile == .modern }, devices)
        XCTAssertEqual(state.bundles[devices[0].id], bundle)
    }

    func testRepairNeedsThePublishedKeys() async throws {
        let (f, transport) = try await fixture(.modern)
        let bob = try await bobDevices(f)[0]
        let before = try await f.engines(f.aStore, account: f.alice)
        await transport.answers.fail(bob.deviceID, XMPPIQError.stanza(condition: "item-not-found"))
        do { try await f.a.repairSession(account: f.alice, deviceID: bob.id, transport: transport); XCTFail("Repaired with stored keys") }
        catch { XCTAssertEqual(error as? OMEMOError, .noDevices) }
        let after = try await f.engines(f.aStore, account: f.alice)
        XCTAssertEqual(after, before)
    }
}
