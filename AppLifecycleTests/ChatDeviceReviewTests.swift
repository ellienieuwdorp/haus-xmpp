import XCTest
import OMEMO
import XMPPProtocol
@testable import HausXMPP

final class ChatDeviceReviewTests: XCTestCase {
    private let account = "me@example.org", contact = "alex@example.org", member = "maya@example.org"

    private func device(_ jid: String, _ id: UInt32, _ profile: XMPPOMEMOProfile = .modern, trust: DeviceTrust = .undecided,
                        active: Bool = true, changed: Bool = false, added: Date? = nil) -> EncryptionDevice {
        let keys = OwnDeviceReview.sampleIdentities[Int(id % 2)]
        return EncryptionDevice(jid: jid, profile: profile, deviceID: id, identityKey: profile == .legacy ? keys.legacy : keys.modern,
                                trust: trust, active: active, identityChanged: changed, addedAt: added)
    }

    // A new key under a known device ID is called out as unusual; a new device keeps the plain wording.
    func testCardCallsOutAChangedIdentity() {
        let waiting = ChatDeviceReview.devices([device(contact, 4, changed: true), device(contact, 5)], account: account, isGroup: false)
        XCTAssertTrue(ChatDeviceReview.identityChanged(waiting))
        XCTAssertFalse(ChatDeviceReview.identityChanged([device(contact, 5)]))
        XCTAssertFalse(ChatDeviceReview.identityChanged(ChatDeviceReview.devices([device(contact, 4, active: false, changed: true)],
                                                                                 account: account, isGroup: false)))
        XCTAssertEqual(ChatDeviceReview.headline(sendingWaits: true, isGroup: false, ownDevicesOnly: false, identityChanged: true, title: "Alex"),
                       "Alex’s device changed its identity")
        XCTAssertEqual(ChatDeviceReview.headline(sendingWaits: true, isGroup: false, ownDevicesOnly: true, identityChanged: true, title: "Alex"),
                       "A device on your account changed its identity")
        XCTAssertEqual(ChatDeviceReview.headline(sendingWaits: false, isGroup: true, ownDevicesOnly: false, identityChanged: true, title: "Room"),
                       "A device in this group changed its identity")
        XCTAssertEqual(ChatDeviceReview.headline(sendingWaits: true, isGroup: false, ownDevicesOnly: false, identityChanged: false, title: "Alex"),
                       "Alex added a new device")
        XCTAssertTrue(ChatDeviceReview.explanation(sendingWaits: true, identityChanged: true, isGroup: false).hasPrefix("That’s unusual"))
        XCTAssertTrue(ChatDeviceReview.explanation(sendingWaits: false, identityChanged: true, isGroup: false).hasSuffix("to read its messages."))
        XCTAssertTrue(ChatDeviceReview.explanation(sendingWaits: true, identityChanged: false, isGroup: true).hasPrefix("Check its fingerprint"))
    }

    func testDetailsSayWhyAChatUsesOlderEncryption() {
        func notes(_ profile: XMPPOMEMOProfile, _ legacyOnly: [EncryptionDevice], missed: [String: Int] = [:]) -> [String] {
            var overview = EncryptionOverview(profile: profile, localDeviceID: 1, localFingerprint: "", devices: legacyOnly,
                                              hasIncompatibleDevices: !missed.isEmpty, isPeerKnown: true)
            overview.legacyOnlyDevices = legacyOnly
            overview.unconfirmedDevices = legacyOnly.filter(\.trust.permitsEncryption)
            overview.otherVersionOnlyDevices = missed
            return EncryptionVersionCopy.notes(overview, account: account, peer: contact, name: "Alex")
        }
        let theirs = device(contact, 4, .legacy, trust: .automatic), own = device(account, 5, .legacy, trust: .accepted)
        XCTAssertEqual(notes(.modern, []), [])
        XCTAssertEqual(notes(.modern, [device(contact, 4, .legacy)]), [], "The review card asks about it")
        XCTAssertEqual(notes(.legacy, [theirs]), ["Newer encryption can’t be used with one of Alex’s devices, so this chat uses the older kind. "
            + "Messages stay encrypted, but servers can see reactions, receipts and unsends."])
        XCTAssertTrue(notes(.legacy, [own])[0].hasPrefix("Newer encryption can’t be used with one of your devices, so"))
        XCTAssertTrue(notes(.legacy, [own, theirs])[0].hasPrefix("Newer encryption can’t be used with one of your devices and one of Alex’s, so"))
        XCTAssertEqual(notes(.modern, [], missed: [contact: 1]), ["1 of Alex’s devices can’t read what is sent here."])
    }

    // Whose device is missing is named, and a device that waits for approval is asked about first.
    func testAHiddenDeviceAsksInsteadOfFallingBack() {
        var overview = EncryptionOverview(profile: .modern, localDeviceID: 1, localFingerprint: "", devices: [], isPeerKnown: true)
        XCTAssertNil(VersionChoice(overview, account: account, name: "Alex"))
        let theirs = device(contact, 4, trust: .verified, active: false), own = device(account, 4, trust: .accepted, active: false)
        overview.withheldDevices = [own, theirs]
        let both = VersionChoice(overview, account: account, name: "Alex")
        XCTAssertEqual(both?.title, "Newer encryption is missing for Alex and your other device")
        XCTAssertEqual(both?.devices, [own.id, theirs.id])
        overview.withheldDevices = [theirs]
        XCTAssertEqual(VersionChoice(overview, account: account, name: "Alex")?.title, "Newer encryption is missing for Alex")
        XCTAssertTrue(DeviceTrustFacts(overview, peer: contact).needsReview)
        overview.withheldDevices = [own]
        XCTAssertEqual(VersionChoice(overview, account: account, name: "Alex")?.title, "Newer encryption is missing for your other device")

        var asking = EncryptionOverview(profile: .modern, localDeviceID: 1, localFingerprint: "", devices: [device(contact, 5)], isPeerKnown: true)
        asking.withheldDevices = overview.withheldDevices
        XCTAssertNil(VersionChoice(asking, account: account, name: "Alex"))
    }

    // One that reads only older encryption is reviewed as the new device it is, not as one that only sent something.
    func testAWaitingLegacyOnlyDeviceHoldsSending() {
        let trusted = device(contact, 4, trust: .verified), waiting = device(contact, 5, .legacy)
        var overview = EncryptionOverview(profile: .modern, localDeviceID: 1, localFingerprint: "", devices: [trusted, waiting], isPeerKnown: true)
        XCTAssertFalse(overview.needsTrust)
        XCTAssertTrue(overview.needsIncomingReview)
        overview.legacyOnlyDevices = [waiting]
        XCTAssertTrue(overview.needsTrust)
        XCTAssertFalse(overview.needsIncomingReview)
        XCTAssertEqual(DeviceTrustFacts(overview, peer: contact).peerTrust, [.verified, .undecided])
    }

    // Chat details count a device that joined others lately and was trusted without a question, never as verified.
    func testADeviceAddedBesideKnownOnesIsCalledNewForAWeek() {
        let now = Date(timeIntervalSince1970: 1_790_000_000), yesterday = now.addingTimeInterval(-86_400)
        let known = device(contact, 4, trust: .accepted), added = device(contact, 5, trust: .automatic, added: yesterday)
        func new(_ devices: [EncryptionDevice], at now: Date) -> [UInt32] { ChatDeviceReview.newDevices(devices, of: contact, now: now).map(\.deviceID) }
        XCTAssertEqual(new([known, added, device(account, 7, trust: .automatic, added: yesterday)], at: now), [5])
        XCTAssertEqual(new([known, added], at: now.addingTimeInterval(7 * 86_400)), [])
        XCTAssertEqual(new([device(contact, 4, trust: .automatic, added: yesterday), added], at: now), [], "a first contact's devices arrive together")
        XCTAssertEqual(new([known, device(contact, 5, trust: .verified, added: yesterday)], at: now), [])
        XCTAssertTrue(ChatDeviceReview.devices([added], account: account, isGroup: false).isEmpty)
        XCTAssertTrue(ChatDeviceReview.devices([added], account: account, isGroup: true).isEmpty)
        XCTAssertTrue(added.reviewStatus.hasPrefix("Trusted automatically · added "))
    }

    // Sending waits on one version, reading on the other; decided and no longer advertised devices are not asked about.
    func testDirectChatListsUndecidedDevicesOfBothOwners() {
        let devices = [device(account, 7), device(contact, 9, .legacy), device(contact, 4), device(contact, 5, trust: .accepted),
                       device(contact, 6, trust: .rejected), device(contact, 8, active: false), device(account, 3, trust: .verified)]
        let listed = ChatDeviceReview.devices(devices, account: account, isGroup: false)
        XCTAssertEqual(listed.map(\.deviceID), [4, 9, 7])
    }

    // The account's own blocked device is left out of group sends instead and is not listed.
    func testGroupListsDevicesThatHoldItsSends() {
        let devices = [device(member, 2, trust: .rejected), device(member, 1), device(account, 3, trust: .rejected),
                       device(member, 5, trust: .accepted)]
        let listed = ChatDeviceReview.devices(devices, account: account, isGroup: true)
        XCTAssertEqual(listed.map(\.deviceID), [1, 2])
        XCTAssertEqual(ChatDeviceReview.devices(devices, account: account, isGroup: false).map(\.deviceID), [1])
    }

    func testOutcomeIsReadFromTheStoredRecord() {
        let listed = device(contact, 4)
        XCTAssertNil(ChatDeviceReview.outcome(of: listed, in: [listed], account: account, isGroup: false))
        XCTAssertEqual(ChatDeviceReview.outcome(of: listed, in: [device(contact, 4, trust: .accepted)], account: account, isGroup: false), .accepted)
        XCTAssertEqual(ChatDeviceReview.outcome(of: listed, in: [device(contact, 4, trust: .rejected)], account: account, isGroup: false), .rejected)
        XCTAssertNil(ChatDeviceReview.outcome(of: listed, in: [], account: account, isGroup: false))
        XCTAssertNil(ChatDeviceReview.outcome(of: listed, in: [device(contact, 4, active: false)], account: account, isGroup: false))

        let groupDevice = device(member, 1)
        XCTAssertNil(ChatDeviceReview.outcome(of: groupDevice, in: [device(member, 1, trust: .rejected)], account: account, isGroup: true))
        XCTAssertEqual(ChatDeviceReview.outcome(of: groupDevice, in: [device(member, 1, trust: .verified)], account: account, isGroup: true), .verified)
    }

    // A legacy-OMEMO chat lists an OMEMO 2 device only while it holds messages; once decided and released, the review
    // shows the saved decision rather than asking again.
    func testReadingOnlyDeviceKeepsTheSavedDecisionAfterLeavingTheChat() {
        let listed = device(contact, 4, .modern)
        XCTAssertEqual(ChatDeviceReview.devices([device(contact, 2, .legacy, trust: .accepted), listed], account: account, isGroup: false), [listed])
        XCTAssertNil(ChatDeviceReview.outcome(of: listed, in: [device(contact, 2, .legacy, trust: .accepted)], decided: [:], account: account, isGroup: false))
        XCTAssertEqual(ChatDeviceReview.outcome(of: listed, in: [], decided: [listed.id: .accepted], account: account, isGroup: false), .accepted)
        XCTAssertEqual(ChatDeviceReview.outcome(of: listed, in: [], decided: [listed.id: .verified], account: account, isGroup: false), .verified)
        XCTAssertEqual(ChatDeviceReview.outcome(of: listed, in: [], decided: [listed.id: .rejected], account: account, isGroup: false), .rejected)
        XCTAssertEqual(ChatDeviceReview.outcome(of: listed, in: [device(contact, 4, .modern, trust: .rejected)], decided: [listed.id: .accepted],
                                                account: account, isGroup: false), .rejected)
        // A decision saved for another key of the same device ID is not this one's.
        let replaced = EncryptionDevice(jid: contact, profile: .modern, deviceID: 4, identityKey: OwnDeviceReview.sampleIdentities[1].modern,
                                        trust: .undecided, active: true, identityChanged: true)
        XCTAssertNil(ChatDeviceReview.outcome(of: replaced, in: [], decided: [listed.id: .accepted], account: account, isGroup: false))
    }
}
