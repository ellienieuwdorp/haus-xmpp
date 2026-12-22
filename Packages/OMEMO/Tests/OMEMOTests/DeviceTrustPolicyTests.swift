import Foundation
import Testing
import OMEMOCrypto
import XMPPProtocol
@testable import OMEMO

private let alice = "alice@localhost"

// One identity as both OMEMO versions publish it under one device ID.
private struct Identity {
    let bundles: [XMPPOMEMOProfile: XMPPOMEMOBundle]

    init(deviceID: UInt32) throws {
        let legacy = try OMEMOEngine(profile: .legacy, deviceID: deviceID, preKeyCount: 1)
        let modern = try OMEMOEngine(profile: .modern, sharingIdentityWith: legacy, preKeyCount: 1)
        bundles = try [.legacy: Self.wire(legacy.bundle(), .legacy), .modern: Self.wire(modern.bundle(), .modern)]
    }

    private static func wire(_ bundle: DeviceBundle, _ profile: XMPPOMEMOProfile) -> XMPPOMEMOBundle {
        XMPPOMEMOBundle(profile: profile, deviceID: bundle.deviceID, identityKey: bundle.identityKey, signedPreKeyID: bundle.signedPreKeyID,
                        signedPreKey: bundle.signedPreKey, signedPreKeySignature: bundle.signedPreKeySignature, preKeys: bundle.preKeys)
    }
}

extension AccountEncryptionState {
    @discardableResult
    fileprivate mutating func see(_ identity: Identity, _ profile: XMPPOMEMOProfile) throws -> EncryptionDevice {
        let bundle = try #require(identity.bundles[profile])
        observe(bundle, owner: alice, profile: profile, id: bundle.deviceID, at: Date(timeIntervalSince1970: 0))
        return try #require(devices.last)
    }

    // Written and read again, as another process or the next launch does.
    fileprivate func reopened() throws -> AccountEncryptionState {
        try JSONDecoder().decode(AccountEncryptionState.self, from: JSONEncoder().encode(self))
    }
}

@Test func aNewDeviceIsTrustedAutomaticallyUntilItsOwnerHasAVerifiedOne() throws {
    var state = AccountEncryptionState(engines: [:])
    let first = try state.see(Identity(deviceID: 1), .legacy)
    #expect(first.trust == .automatic && !first.identityChanged)
    // Accepting is not verifying.
    state.decide(.accepted, about: first)
    #expect(try state.see(Identity(deviceID: 2), .legacy).trust == .automatic)

    state.decide(.verified, about: first)
    #expect(state.devices.first { $0.deviceID == 2 }?.trust == .automatic, "A device trusted before stays trusted")
    let third = try Identity(deviceID: 3)
    #expect(try state.see(third, .legacy).trust == .undecided)
    #expect(try state.see(third, .modern).trust == .undecided, "Verified in the other version counts")
    // The server replaces the verified key and puts it back: neither lets another device in.
    #expect(try state.see(Identity(deviceID: 1), .legacy).trust == .undecided)
    state = try state.reopened()
    #expect(state.devices.first { $0.deviceID == 3 }?.trust == .undecided)
    #expect(try state.see(Identity(deviceID: 4), .legacy).trust == .undecided)
}

@Test func onlyAcceptingWithoutVerifyingLetsNewDevicesInAgain() throws {
    var state = AccountEncryptionState(engines: [:])
    let earlier = try state.see(Identity(deviceID: 1), .modern), verified = try state.see(Identity(deviceID: 2), .modern)
    state.decide(.verified, about: verified)
    state.decide(.rejected, about: verified)
    state = try state.reopened()
    let second = try state.see(Identity(deviceID: 3), .modern), third = try state.see(Identity(deviceID: 4), .modern)
    #expect(second.trust == .undecided && third.trust == .undecided)
    // Neither confirming a device trusted before nor accepting one of two answers for the other.
    state.decide(.accepted, about: third)
    state.decide(.rejected, about: second)
    state.decide(.accepted, about: earlier)
    #expect(try state.see(Identity(deviceID: 5), .modern).trust == .undecided)
    state.decide(.accepted, about: try #require(state.devices.last))
    #expect(try state.see(Identity(deviceID: 6), .modern).trust == .automatic)
}

// The server lists a device of its own, withdraws it while the user verifies the real one, and lists it again.
@Test func aDeviceHiddenWhileItsOwnerIsVerifiedWaitsWhenItReturns() throws {
    var state = AccountEncryptionState(engines: [:])
    let real = try state.see(Identity(deviceID: 1), .modern), extra = try Identity(deviceID: 2)
    #expect(try state.see(extra, .modern).trust == .automatic)
    let hidden = try #require(state.devices.firstIndex { $0.deviceID == 2 })
    state.devices[hidden].active = false
    state.decide(.verified, about: real)
    state = try state.reopened()
    #expect(try state.see(extra, .modern).trust == .undecided)
    #expect(try state.see(extra, .legacy).trust == .undecided)
}

// The verified chat refreshes one version only, so the other one's record still looks listed.
@Test func aDeviceHiddenInTheVerifiedVersionWaitsInTheOtherToo() throws {
    var state = AccountEncryptionState(engines: [:])
    let real = try state.see(Identity(deviceID: 1), .legacy), extra = try Identity(deviceID: 2), shown = try Identity(deviceID: 3)
    try state.see(extra, .legacy)
    try state.see(extra, .modern)
    try state.see(shown, .modern)
    try state.see(shown, .legacy)
    let hidden = try #require(state.devices.firstIndex { $0.deviceID == 2 && $0.profile == .legacy })
    state.devices[hidden].active = false
    state.decide(.verified, about: real)
    state = try state.reopened()
    #expect(try state.see(extra, .legacy).trust == .undecided)
    #expect(try state.see(extra, .modern).trust == .undecided)
    #expect(state.devices.filter { $0.deviceID == 3 }.map(\.trust) == [.automatic, .automatic], "It was listed beside the verified one")
}

@Test(arguments: [DeviceTrust.verified, .rejected])
func acceptingADeviceThatDoesNotWaitKeepsNewOnesWaiting(_ earlier: DeviceTrust) throws {
    var state = AccountEncryptionState(engines: [:])
    let device = try state.see(Identity(deviceID: 1), .modern)
    state.decide(.verified, about: device)
    state.decide(earlier, about: device)
    state.decide(.accepted, about: try #require(state.devices.last))
    #expect(state.devices.last?.trust == .accepted)
    #expect(try state.see(Identity(deviceID: 2), .modern).trust == .undecided)
}

// Both versions' records of one device are decided together, the second after the first changed it.
@Test func acceptingADeviceAlreadyTrustedKeepsNewOnesWaiting() throws {
    var state = AccountEncryptionState(engines: [:])
    let known = try Identity(deviceID: 1), verified = try state.see(Identity(deviceID: 2), .modern)
    try state.see(known, .legacy)
    try state.see(known, .modern)
    state.decide(.verified, about: verified)
    state.decide(.rejected, about: verified)
    for _ in 0..<2 {
        for profile in [XMPPOMEMOProfile.legacy, .modern] {
            state.decide(.accepted, about: try #require(state.devices.last { $0.deviceID == 1 && $0.profile == profile }))
        }
    }
    #expect(try state.see(Identity(deviceID: 3), .modern).trust == .undecided)
}

@Test(arguments: [DeviceTrust.accepted, .verified, .rejected])
func aDecisionHoldsForTheSameKeyInTheOtherVersion(_ trust: DeviceTrust) throws {
    var state = AccountEncryptionState(engines: [:])
    let known = try Identity(deviceID: 1), later = try Identity(deviceID: 2)
    let device = try state.see(known, .legacy)
    try state.see(known, .modern)
    state.decide(trust, about: device)
    #expect(state.devices.map(\.trust) == [trust, trust])
    // Also when that version publishes the key only afterwards.
    state.decide(trust, about: try state.see(later, .legacy))
    #expect(try state.see(later, .modern).trust == trust)
}

@Test func aChangedKeyWaitsInWhicheverVersionItShows() throws {
    var state = AccountEncryptionState(engines: [:])
    let original = try Identity(deviceID: 1), replacement = try Identity(deviceID: 1)
    state.decide(.verified, about: try state.see(original, .legacy))
    let changed = try state.see(replacement, .modern)
    #expect(changed.trust == .undecided && changed.identityChanged)
    #expect(try state.reopened().devices.last?.trust == .undecided)
    // One decision about the new key answers for the version that changes later, whose session starts anew.
    state.decide(.accepted, about: try state.see(replacement, .legacy))
    try state.see(original, .modern)
    let returned = try #require(state.devices.last)
    #expect(returned.trust == .undecided && returned.identityChanged, "A key that returns is a changed key")
    let followed = try state.see(replacement, .modern)
    #expect(followed.trust == .accepted && followed.identityChanged)
    #expect(state.devices.filter { $0.profile == .modern && $0.active }.map(\.id) == [followed.id])
}

@Test func aRejectedDeviceStaysRejectedWheneverItReturns() throws {
    var state = AccountEncryptionState(engines: [:])
    let rejected = try Identity(deviceID: 1)
    state.decide(.rejected, about: try state.see(rejected, .legacy))
    #expect(try state.see(Identity(deviceID: 1), .legacy).trust == .undecided)
    #expect(try state.see(rejected, .legacy).trust == .rejected)
    #expect(try state.see(rejected, .modern).trust == .rejected)
    #expect(try state.reopened().devices.filter { $0.trust == .rejected }.count == 2)
}

// The same key under another device ID, as its owner could publish it again.
@Test func aRejectedKeyStaysRejectedUnderAnyDeviceID() throws {
    var state = AccountEncryptionState(engines: [:])
    let key = try #require(try Identity(deviceID: 1).bundles[.modern])
    func see(under id: UInt32, of owner: String = alice) throws -> EncryptionDevice {
        state.observe(key, owner: owner, profile: .modern, id: id, at: Date(timeIntervalSince1970: 0))
        return try #require(state.devices.last)
    }
    let first = try see(under: 1)
    #expect(try see(under: 2).trust == .automatic)
    state.decide(.rejected, about: first)
    #expect(state.devices.map(\.trust) == [.rejected, .rejected])
    #expect(try see(under: 3).trust == .rejected)
    #expect(try see(under: 3, of: "carol@localhost").trust == .automatic)
}

@Test func twoSpellingsOfAnAddressKeepTheStricterDecision() throws {
    for (kept, respelled, expected) in [(DeviceTrust.accepted, DeviceTrust.rejected, DeviceTrust.rejected), (.rejected, .verified, .rejected),
                                        (.verified, .accepted, .accepted)] {
        var state = AccountEncryptionState(engines: [:])
        let device = try state.see(Identity(deviceID: 1), .modern)
        state.devices = [(alice, kept), ("Alice@localhost", respelled)].map { jid, trust in
            EncryptionDevice(jid: jid, profile: .modern, deviceID: 1, identityKey: device.identityKey, trust: trust, active: true, identityChanged: false)
        }
        for _ in 0..<2 {
            let read = try state.reopened()
            #expect(read.devices.map(\.trust) == [expected] && read.devices.map(\.jid) == [alice])
            state.devices.reverse()
        }
    }
}

// What the release before automatic trust reads of a device record.
private struct EarlierDevice: Decodable {
    enum Trust: String, Decodable { case undecided, accepted, verified, rejected }
    let trust: Trust
}
private struct EarlierState: Decodable { let devices: [EarlierDevice] }

@Test func anEarlierReleaseReadsAutomaticTrustAsUndecidedAndItsStateReadsBack() throws {
    var state = AccountEncryptionState(engines: [:])
    let trusted = try Identity(deviceID: 1), replaced = try Identity(deviceID: 2)
    try state.see(trusted, .legacy)
    try state.see(replaced, .legacy)
    try state.see(Identity(deviceID: 2), .legacy)
    let written = try JSONEncoder().encode(state)
    try state.see(Identity(deviceID: 3), .legacy)
    try state.see(Identity(deviceID: 3), .modern)
    let mixed = try JSONEncoder().encode(state)
    #expect(try JSONDecoder().decode(EarlierState.self, from: written).devices.map(\.trust) == [.undecided, .undecided, .undecided])
    #expect(try JSONDecoder().decode(AccountEncryptionState.self, from: written).devices.map(\.trust) == [.automatic, .automatic, .undecided])

    // As that release writes it: nobody answered yet, one device changed its key, and one has a key of its own in each
    // version, which that release did not notice.
    var json = try #require(try JSONSerialization.jsonObject(with: mixed) as? [String: Any])
    json["verifiedOwners"] = nil
    json["devices"] = try #require(json["devices"] as? [[String: Any]]).map { device in
        device.filter { !["automatic", "addedAt"].contains($0.key) }.merging(device["deviceID"] as? Int == 3 ? ["identityChanged": false] : [:]) { $1 }
    }
    let earlier = try JSONDecoder().decode(AccountEncryptionState.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(earlier.devices.map(\.trust) == [.automatic, .undecided, .undecided, .undecided, .undecided])
    #expect(earlier.devices.map(\.identityChanged) == [false, false, true, true, true])
}

// Without the list of guarded owners, only the rejected device still tells that one was verified.
@Test func aRejectedDeviceKeepsItsOwnersNewDevicesWaitingAcrossAnEarlierRelease() throws {
    var state = AccountEncryptionState(engines: [:])
    let verified = try state.see(Identity(deviceID: 1), .modern)
    state.decide(.verified, about: verified)
    state.decide(.rejected, about: verified)
    try state.see(Identity(deviceID: 2), .modern)
    var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
    json["verifiedOwners"] = nil
    var returned = try JSONDecoder().decode(AccountEncryptionState.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(returned.devices.map(\.trust) == [.rejected, .undecided])
    #expect(try returned.see(Identity(deviceID: 3), .modern).trust == .undecided)
}
