import XCTest
import OMEMO
import XMPPProtocol
@testable import HausXMPP

final class OwnDeviceReviewTests: XCTestCase {
    private let account = "me@example.org"

    private func device(_ id: UInt32, _ profile: XMPPOMEMOProfile, identity: Int = 0, trust: DeviceTrust = .undecided,
                        active: Bool = true, changed: Bool = false) -> EncryptionDevice {
        let keys = OwnDeviceReview.sampleIdentities[identity]
        return EncryptionDevice(jid: account, profile: profile, deviceID: id, identityKey: profile == .legacy ? keys.legacy : keys.modern,
                                trust: trust, active: active, identityChanged: changed)
    }

    // One identity published in both versions is one entry decided for both records.
    func testEveryUndecidedDeviceAppearsOnceWithBothVersionsTogether() {
        let devices = [device(9, .modern, identity: 1), device(5, .modern), device(5, .legacy)]
        let candidates = OwnDeviceReview.candidates(devices)
        XCTAssertEqual(candidates.map(\.deviceID), [5, 9])
        XCTAssertEqual(candidates[0].records.map(\.profile), [.legacy, .modern])
        XCTAssertEqual(candidates[0].versions, "Both encryption versions")
        XCTAssertEqual(candidates[1].records.map(\.profile), [.modern])
        XCTAssertEqual(OwnDeviceReview.headline(candidates), "2 devices on your account need review")
    }

    // A device trusted automatically is a notice: it never joins those that hold messages, and "It’s Mine" ends it.
    func testATrustedNewDeviceIsANoticeUntilItIsAcknowledged() throws {
        let candidates = OwnDeviceReview.candidates([device(5, .legacy, trust: .automatic), device(5, .modern, trust: .automatic),
                                                     device(9, .modern, identity: 1, changed: true)])
        XCTAssertEqual(candidates.map(\.waits), [false, true])
        let notice = try XCTUnwrap(candidates.first)
        XCTAssertNil(OwnDeviceReview.outcome(of: notice, in: notice.records), "removal stays on offer")
        let acknowledged = [device(5, .legacy, trust: .accepted), device(5, .modern, trust: .accepted)]
        XCTAssertEqual(OwnDeviceReview.outcome(of: notice, in: acknowledged), .decided(.accepted))
        XCTAssertTrue(OwnDeviceReview.candidates(acknowledged).isEmpty)
    }

    func testDifferentIdentitiesUnderOneDeviceIDAreReviewedSeparately() {
        let candidates = OwnDeviceReview.candidates([device(5, .legacy), device(5, .modern, identity: 1)])
        XCTAssertEqual(candidates.count, 2)
        XCTAssertTrue(candidates.allSatisfy { $0.records.count == 1 })
        XCTAssertNotEqual(candidates[0].fingerprint, candidates[1].fingerprint)
    }

    // A decision elsewhere (a chat's Devices page) on one version leaves only the other version's record to review.
    func testDecidedAndInactiveDevicesAreLeftOut() {
        let devices = [device(5, .legacy, trust: .accepted), device(5, .modern), device(6, .modern, trust: .rejected),
                       device(7, .modern, trust: .verified), device(8, .modern, identity: 1, active: false)]
        let candidates = OwnDeviceReview.candidates(devices)
        XCTAssertEqual(candidates.map(\.deviceID), [5])
        XCTAssertEqual(candidates[0].records.map(\.profile), [.modern])
        XCTAssertTrue(OwnDeviceReview.candidates([]).isEmpty)
    }

    func testChangedIdentityIsCalledOut() {
        let candidates = OwnDeviceReview.candidates([device(5, .legacy), device(5, .modern, changed: true)])
        XCTAssertTrue(candidates[0].identityChanged)
        XCTAssertEqual(OwnDeviceReview.headline(candidates), "A device on your account changed its identity")
        XCTAssertEqual(OwnDeviceReview.headline(OwnDeviceReview.candidates([device(5, .modern)])), "New device on your account")
        // Several waiting devices do not hide the changed one in a count.
        let several = OwnDeviceReview.candidates([device(5, .modern), device(9, .modern, identity: 1, changed: true)])
        XCTAssertEqual(OwnDeviceReview.headline(several), "2 devices on your account need review, one changed its identity")
    }

    // Accepted stays accepted, never verified. Removal is offered only for a device the user has not trusted.
    func testOutcomeIsReadFromTheStoredRecords() throws {
        let candidate = try XCTUnwrap(OwnDeviceReview.candidates([device(5, .legacy), device(5, .modern)]).first)
        func outcome(_ devices: [EncryptionDevice]) -> OwnDeviceOutcome? { OwnDeviceReview.outcome(of: candidate, in: devices) }
        XCTAssertNil(outcome([device(5, .legacy), device(5, .modern)]))
        XCTAssertNil(outcome([device(5, .legacy, trust: .accepted), device(5, .modern)]))
        XCTAssertEqual(outcome([device(5, .legacy, trust: .accepted), device(5, .modern, trust: .accepted)]), .decided(.accepted))
        XCTAssertEqual(outcome([device(5, .legacy, trust: .rejected), device(5, .modern, trust: .rejected)]), .decided(.rejected))
        // A record that is gone (replaced by another key) is not an outcome: the next decision reports the change.
        XCTAssertNil(outcome([device(5, .legacy, trust: .accepted)]))
        // retireOwnDevice stores every record of the device rejected and no longer advertised.
        let removed = [device(5, .legacy, trust: .rejected, active: false), device(5, .modern, trust: .rejected, active: false)]
        XCTAssertEqual(outcome(removed), .removed)

        XCTAssertTrue(OwnDeviceReview.offersRemoval(after: nil))
        XCTAssertTrue(OwnDeviceReview.offersRemoval(after: .decided(.rejected)))
        XCTAssertFalse(OwnDeviceReview.offersRemoval(after: .decided(.accepted)))
        XCTAssertFalse(OwnDeviceReview.offersRemoval(after: .decided(.verified)))
        XCTAssertFalse(OwnDeviceReview.offersRemoval(after: .removed))
    }
}
