import XCTest
import OMEMO
import XMPPProtocol
@testable import HausXMPP

// Chat-level state derives from stored facts only, so launch, disconnect and reconnect cannot flip it.
final class ChatCapabilitiesTests: XCTestCase {
    private func direct(_ knowledge: EncryptionKnowledge, review: Bool = false, uploads: Bool = true, ready: Bool) -> ChatCapabilities {
        ChatCapabilities.derive(isDemo: false, isGroup: false, knowledge: knowledge, reviewPending: review, uploadAvailable: uploads, sessionReady: ready)
    }

    private func group(_ knowledge: EncryptionKnowledge, joined: Bool, issue: String? = nil, ready: Bool) -> ChatCapabilities {
        ChatCapabilities.derive(isDemo: false, isGroup: true, knowledge: knowledge, reviewPending: false,
                                groupJoined: joined, groupIssue: issue, uploadAvailable: true, sessionReady: ready)
    }

    private let verified = DeviceTrustFacts(peerTrust: [.verified], needsReview: false, peerKnown: true)

    // The refresh fence moves stored → refreshed → stored → refreshed.
    func testConnectDisconnectReconnectNeverChangesEncryptionOrAttach() {
        let accepted = DeviceTrustFacts(peerTrust: [.accepted], needsReview: false, peerKnown: true)
        let empty = DeviceTrustFacts(peerTrust: [], needsReview: false, peerKnown: true)
        for facts in [verified, accepted, empty] {
            let sequence: [(EncryptionKnowledge, Bool)] = [(.stored(facts), false), (.stored(facts), true), (.refreshed(facts), true),
                                                           (.stored(facts), false), (.stored(facts), true), (.refreshed(facts), true)]
            let values = sequence.map { direct($0.0, ready: $0.1) }
            XCTAssertEqual(Set(values.map { "\($0)" }).count, 1, "\(facts): \(values)")
        }
        // A group keeps its pill; only sending follows the room presence.
        let facts = DeviceTrustFacts(peerTrust: [.accepted, .verified], needsReview: false, peerKnown: true)
        let steps = [group(.stored(facts), joined: false, ready: false), group(.refreshed(facts), joined: true, ready: true),
                     group(.stored(facts), joined: false, ready: false), group(.refreshed(facts), joined: true, ready: true)]
        XCTAssertEqual(Set(steps.map { "\($0.encryption)" }), ["encrypted(verified: false)"])
        XCTAssertEqual(steps.map(\.canSend), [false, true, false, true])
        XCTAssertEqual(Set(steps.map(\.deviceCount)), [2])
    }

    // Only a completed answer makes it unavailable.
    func testPendingIsNotUnavailable() {
        XCTAssertEqual(direct(.pending, ready: false).encryption, .pending)
        XCTAssertNil(direct(.pending, ready: false).deviceCount)
        let neverFetched = DeviceTrustFacts(peerTrust: [], needsReview: false, peerKnown: false)
        XCTAssertEqual(direct(.stored(neverFetched), ready: true).encryption, .pending)
        XCTAssertEqual(direct(.refreshed(neverFetched), ready: true).encryption, .unavailable("No compatible encryption devices"))
        let answeredEmpty = DeviceTrustFacts(peerTrust: [], needsReview: false, peerKnown: true)
        XCTAssertEqual(direct(.stored(answeredEmpty), ready: false).encryption, .unavailable("No compatible encryption devices"),
                       "a stored empty answer survives relaunch")
        XCTAssertEqual(group(.pending, joined: false, ready: false).encryption, .pending)
        XCTAssertEqual(group(.stored(verified), joined: false, issue: "Not a member", ready: true).encryption, .unavailable("Not a member"))
        XCTAssertEqual(group(.stored(verified), joined: true, issue: "Old failure", ready: true).encryption, .encrypted(verified: true))
    }

    // A removal holds across disconnects until the room admits us again; only a kick, or a membership read that lists
    // us again, offers a rejoin.
    func testARemovalHoldsUntilAJoinAndOnlyAKeptMembershipOffersRejoin() {
        let me = "me@example.org"
        var room = GroupChatState(members: [me])
        room.joined = true
        room.noteRemoval(.kicked)
        XCTAssertFalse(room.joined)
        XCTAssertEqual(room.removal, .kicked)
        XCTAssertTrue(room.mayRejoin)
        XCTAssertEqual(room.status(account: me), "You’re not a member of this group")
        room.joined = false
        XCTAssertEqual(room.removal, .kicked, "a disconnect keeps it")
        room.joined = true
        XCTAssertNil(room.removal, "being admitted ends it")
        XCTAssertFalse(room.mayRejoin)
        for removal in [XMPPGroupRemoval.banned, .notMember] {
            var refused = GroupChatState(members: [me])
            refused.noteRemoval(removal)
            XCTAssertFalse(refused.mayRejoin, "\(removal)")
            refused.noteRemoval(removal)
            refused.noteMembershipConfirmed()
            XCTAssertTrue(refused.mayRejoin, "the room lists us again")
            refused.noteRemoval(removal)
            XCTAssertTrue(refused.mayRejoin, "the same reason again changes nothing")
            refused.noteRemoval(.kicked)
            refused.noteRemoval(removal)
            XCTAssertFalse(refused.mayRejoin, "a new removal starts over")
        }
        var member = GroupChatState(members: [me])
        member.noteMembershipConfirmed()
        XCTAssertFalse(member.mayRejoin, "nothing to rejoin without a removal")
    }

    func testOnlyAMembershipChangeOrAFailureRestartsTheGroup() throws {
        let me = "me@example.org", connection = UUID()
        var room = GroupChatState(members: [me])
        let first = try XMPPGroupRoomSnapshot(room: "r@example.org", members: [me], revision: 1, joined: true)
        XCTAssertTrue(room.noteMembership(first, connection: connection))
        XCTAssertFalse(room.noteMembership(first, connection: connection), "someone went away")
        room.noteFailure(XMPPGroupError.incompleteMembership, issue: "Could not read the members.")
        XCTAssertTrue(room.noteMembership(first, connection: connection), "a failed send is tried again")
        XCTAssertTrue(room.noteMembership(first, connection: UUID()), "another connection counts anew")
    }

    func testAJoinFailureHoldsUntilTheRoomAdmitsUsAndALostConnectionIsNone() {
        let me = "me@example.org"
        var room = GroupChatState(members: [me])
        room.noteJoinFailure(XMPPClientError.notConnected)
        XCTAssertNil(room.joinFailure)
        room.noteJoinFailure(XMPPGroupJoinFailure.refused(condition: "conflict"))
        room.joined = false
        XCTAssertEqual(room.status(account: me), "Another member uses your nickname.")
        room.joined = true
        XCTAssertNil(room.joinFailure)
        room.noteJoinFailure(XMPPGroupError.notMember)
        XCTAssertEqual(room.removal, .notMember, "a removal, not a failure to retry")
        XCTAssertNil(room.joinFailure)
    }

    func testAttachFollowsRememberedUploadsNotTheSocket() {
        XCTAssertFalse(direct(.stored(verified), uploads: false, ready: true).canAttach)
        XCTAssertTrue(direct(.stored(verified), uploads: true, ready: false).canAttach)
        XCTAssertTrue(direct(.stored(verified), ready: false).canSend, "a 1:1 message is queued offline")
        XCTAssertTrue(direct(.pending, uploads: true, ready: false).canAttach)
        XCTAssertTrue(group(.stored(verified), joined: false, ready: false).canAttach)
        let demo = ChatCapabilities.derive(isDemo: true, isGroup: false, knowledge: .pending, reviewPending: false, uploadAvailable: false, sessionReady: false)
        XCTAssertTrue(demo.canAttach)
    }

    func testThrownDiscoveryKeepsTheServiceAndACompletedNilClearsIt() throws {
        let suite = "haus.xmpp.tests.uploads.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let memory = UploadServiceMemory(defaults: defaults)
        let account = "alice@example.org"
        let service = XMPPUploadService(jid: "upload.example.org", maximumFileSize: 10_485_760)
        XCTAssertNil(memory.load(account: account))

        var current = memory.settle(account: account, previous: nil, discovery: .success(service))
        XCTAssertEqual(current, service)
        XCTAssertEqual(memory.load(account: account), service, "a relaunch restores it")
        XCTAssertNil(memory.load(account: "bob@example.org"), "per account")

        XCTAssertTrue(memory.isFresh(account: account))
        XCTAssertFalse(memory.isFresh(account: account, now: .now.addingTimeInterval(UploadServiceMemory.lifetime + 1)))
        current = memory.settle(account: account, previous: current, discovery: .failure(XMPPClientError.connectionClosed),
                                now: .now.addingTimeInterval(UploadServiceMemory.lifetime + 1))
        XCTAssertEqual(current, service, "a thrown discovery keeps the last answer")
        XCTAssertEqual(memory.load(account: account), service)
        XCTAssertFalse(memory.isFresh(account: account, now: .now.addingTimeInterval(UploadServiceMemory.lifetime + 1)),
                       "and does not count as a fresh one")

        current = memory.settle(account: account, previous: current, discovery: .success(nil))
        XCTAssertNil(current, "a completed answer without uploads is definitive")
        XCTAssertNil(memory.load(account: account))

        _ = memory.settle(account: account, previous: nil, discovery: .success(XMPPUploadService(jid: "upload.example.org", maximumFileSize: nil)))
        XCTAssertEqual(memory.load(account: account)?.maximumFileSize, nil)
        memory.forget(account: account)
        XCTAssertNil(memory.load(account: account), "sign-out clears it")
        XCTAssertFalse(memory.isFresh(account: account))
    }

    // Discovery can end after `.ready`. Stranded uploads fail as "no longer offered" only against a known answer, so
    // with nothing stored the answer that comes after `.ready` must settle them, or they hold their chats.
    func testStrandedUploadsWaitForAKnownAnswerAndAreSettledByIt() {
        let service = XMPPUploadService(jid: "upload.example.org", maximumFileSize: nil)
        let timedOut: Result<XMPPUploadService?, any Error> = .failure(XMPPClientError.timedOut)

        var gate = UploadReconciliation()
        gate.setupStarted(discovers: true)
        XCTAssertTrue(gate.reconcilesAtReady(stored: service), "a stored service is a known answer")
        XCTAssertFalse(gate.reconcilesAtReady(stored: nil), "a stale \"none\" fails nothing")
        XCTAssertFalse(gate.discoverySettled(timedOut, previous: nil, ready: false))
        XCTAssertFalse(gate.reconcilesAtReady(stored: nil), "a discovery that threw before `.ready` is not an answer")
        XCTAssertFalse(gate.discoverySettled(timedOut, previous: nil, ready: true))

        gate.setupStarted(discovers: true)
        XCTAssertFalse(gate.discoverySettled(.success(nil), previous: nil, ready: false), "not ready yet")
        XCTAssertTrue(gate.reconcilesAtReady(stored: nil), "this connection answered \"none\" before `.ready`")

        let afterReady: [(XMPPUploadService?, XMPPUploadService?, Bool)] = [(nil, nil, true), (nil, service, true), (service, nil, true), (service, service, false)]
        for (previous, found, settles) in afterReady {
            gate.setupStarted(discovers: true)
            XCTAssertEqual(gate.discoverySettled(.success(found), previous: previous, ready: true), settles,
                           "after `.ready`: stored \(String(describing: previous)), found \(String(describing: found))")
        }

        gate.setupStarted(discovers: false)
        XCTAssertTrue(gate.reconcilesAtReady(stored: nil), "a resume trusting a fresh stored \"none\"")
    }

    func testRetainedCiphertextForcesReviewOnlyForThatChat() {
        XCTAssertEqual(direct(.stored(verified), review: true, ready: true).encryption, .needsReview)
        XCTAssertEqual(direct(.pending, review: true, ready: false).encryption, .needsReview)
        XCTAssertEqual(direct(.stored(verified), review: false, ready: true).encryption, .encrypted(verified: true))
        let undecided = DeviceTrustFacts(peerTrust: [.undecided, .verified], needsReview: true, peerKnown: true)
        XCTAssertEqual(direct(.stored(undecided), ready: false).encryption, .needsReview)
    }

    // Decoded because `EncryptionDevice` has no public initializer.
    private func device(_ jid: String, _ id: UInt32, _ trust: DeviceTrust, active: Bool = true) throws -> EncryptionDevice {
        let json: [String: Any] = ["jid": jid, "profile": "modern", "deviceID": id, "identityKey": Data(repeating: UInt8(id), count: 32).base64EncodedString(),
                                   "trust": trust.rawValue, "active": active, "identityChanged": false]
        return try JSONDecoder().decode(EncryptionDevice.self, from: JSONSerialization.data(withJSONObject: json))
    }

    // Even when every listed device is verified.
    func testGroupMemberWithoutDevicesIsNotVerified() throws {
        let me = "me@example.org", bob = "bob@example.org", carol = "carol@example.org"
        let bobVerified = try device(bob, 11, .verified)
        let carolVerified = try device(carol, 12, .verified)
        var room = GroupChatState(members: [me, bob, carol], devices: [try device(me, 1, .accepted), bobVerified])
        room.joined = true
        let noCarol = DeviceTrustFacts(room, account: me)
        XCTAssertFalse(noCarol.everyPeerHasDevice)
        XCTAssertEqual(group(.stored(noCarol), joined: true, ready: true).encryption, .encrypted(verified: false))

        room.devices.append(try device(carol, 12, .verified, active: false))
        XCTAssertEqual(group(.stored(DeviceTrustFacts(room, account: me)), joined: true, ready: true).encryption, .encrypted(verified: false),
                       "an inactive device does not count")

        room.devices = [try device(me, 1, .accepted), bobVerified, carolVerified]
        let everyone = DeviceTrustFacts(room, account: me)
        XCTAssertTrue(everyone.everyPeerHasDevice, "our own devices never count for or against the group")
        XCTAssertEqual(group(.stored(everyone), joined: true, ready: true).encryption, .encrypted(verified: true))

        room.devices = [bobVerified, try device(carol, 12, .accepted)]
        XCTAssertEqual(group(.stored(DeviceTrustFacts(room, account: me)), joined: true, ready: true).encryption, .encrypted(verified: false),
                       "accepted is not verified")
    }

    // Only a message that could be sealed, or a later check of the members, ends the wait.
    func testGroupWaitingForAMembersKeysIsNotEncrypted() throws {
        let me = "me@example.org", bob = "bob@example.org", carol = "carol@example.org"
        var room = GroupChatState(members: [me, bob, carol], devices: [try device(bob, 11, .accepted)])
        room.joined = true
        func encryption() -> ChatCapabilities.Encryption { group(.stored(DeviceTrustFacts(room, account: me)), joined: true, ready: true).encryption }
        room.noteFailure(OMEMOError.membersWithoutKeys([carol]))
        XCTAssertEqual(encryption(), .unavailable("Waiting for encryption keys"))
        room.noteFailure(OMEMOError.concurrentChange)
        XCTAssertEqual(room.withoutKeys, [carol])
        room.noteFailure(OMEMOError.trustRequired)
        XCTAssertEqual(room.withoutKeys, [], "only a review is left")
        room.noteFailure(OMEMOError.membersWithoutKeys([carol]))
        room.notePrepared()
        XCTAssertEqual(encryption(), .encrypted(verified: false))
    }

    func testAMessageWaitingForKeysOrAServerIsNotedUntilAPassGetsThem() throws {
        var attention = EncryptionAttention()
        for wait in [OMEMOError.noDevices, .listUnanswered(isOwn: false), .listUnanswered(isOwn: true)] {
            for _ in 0..<2 {
                attention.hold(["bob@example.org": try XCTUnwrap(wait.errorDescription)], shownChat: nil)
                attention.settlePass(heldForTrust: [])
                XCTAssertEqual(attention.waits, ["bob@example.org": wait])
            }
        }
        attention.settlePass(heldForTrust: [])
        XCTAssertEqual(attention.waits, [:])
    }

    // The group pill follows `groupRecipients`: an undecided own device and another member's rejected device still hold
    // the group.
    func testRejectedOwnDeviceDoesNotHoldTheGroup() throws {
        let me = "me@example.org", bob = "bob@example.org"
        let bobAccepted = try device(bob, 11, .accepted)
        var room = GroupChatState(members: [me, bob], devices: [try device(me, 1, .rejected), bobAccepted])
        room.joined = true
        XCTAssertFalse(room.needsReview(account: me))
        XCTAssertEqual(group(.stored(DeviceTrustFacts(room, account: me)), joined: true, ready: true).encryption, .encrypted(verified: false))

        room.devices = [try device(me, 1, .undecided), bobAccepted]
        XCTAssertTrue(room.needsReview(account: me), "an undecided own device needs review")
        room.devices = [try device(me, 1, .accepted), try device(bob, 11, .rejected)]
        XCTAssertTrue(room.needsReview(account: me), "another member's rejected device holds the group")
        XCTAssertEqual(group(.stored(DeviceTrustFacts(room, account: me)), joined: true, ready: true).encryption, .needsReview)
    }

    // Other holds are footnotes.
    func testTrustHeldSendShowsReviewForThatChatOnly() throws {
        var attention = EncryptionAttention()
        let bob = "bob@example.org", carol = "carol@example.org", dave = "dave@example.org"
        let trust = try XCTUnwrap(OMEMOError.trustRequired.errorDescription)
        let noDevices = try XCTUnwrap(OMEMOError.noDevices.errorDescription)
        let changed = try XCTUnwrap(OMEMOError.recipientSetChanged.errorDescription)
        let held = attention.hold([bob: trust, carol: noDevices, dave: changed], shownChat: carol)
        XCTAssertEqual(held, [bob])
        XCTAssertEqual(attention.heldForTrust, [bob])
        XCTAssertEqual(attention.diagnostics, noDevices, "the shown chat's reason is the footnote")
        XCTAssertEqual(direct(.stored(verified), review: attention.heldForTrust.contains(bob), ready: true).encryption, .needsReview)
        XCTAssertEqual(direct(.stored(verified), review: attention.heldForTrust.contains(carol), ready: true).encryption, .encrypted(verified: true))
        XCTAssertEqual(direct(.stored(verified), review: attention.heldForTrust.contains(dave), ready: true).encryption, .encrypted(verified: true))

        // A changed identity is a trust decision too; a group hold is keyed by its room.
        attention.hold(["room@muc.example.org": try XCTUnwrap(OMEMOError.identityChanged.errorDescription)], shownChat: nil)
        XCTAssertEqual(attention.heldForTrust, [bob, "room@muc.example.org"])
        XCTAssertEqual(attention.diagnostics, noDevices, "a hold for another chat leaves the footer alone")

        attention.trustDecided(in: bob)
        XCTAssertEqual(attention.heldForTrust, ["room@muc.example.org"])
        attention.settlePass(heldForTrust: [])
        XCTAssertTrue(attention.heldForTrust.isEmpty, "a completed pass that held nothing clears the marks")
    }
}
