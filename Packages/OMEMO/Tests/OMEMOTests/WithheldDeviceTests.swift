import Foundation
import Testing
import MessageStore
import OMEMOCrypto
import XMPPProtocol
@testable import OMEMO

private let me = "me@localhost", bob = "bob@localhost"

// One device in both versions, or its keys under another ID.
private struct Keys {
    let legacy: XMPPOMEMOBundle, modern: XMPPOMEMOBundle
    let identity: Data

    init(_ id: UInt32) throws {
        let first = try OMEMOEngine(profile: .legacy, deviceID: id), second = try OMEMOEngine(profile: .modern, sharingIdentityWith: first)
        identity = try OMEMOEngine.fingerprintBytes(for: first.identityKey, profile: .legacy)
        legacy = Self.wire(try first.bundle(), .legacy, id)
        modern = Self.wire(try second.bundle(), .modern, id)
    }

    func moved(to id: UInt32) -> XMPPOMEMOBundle { Self.wire(legacy, id) }

    private static func wire(_ bundle: DeviceBundle, _ profile: XMPPOMEMOProfile, _ id: UInt32) -> XMPPOMEMOBundle {
        XMPPOMEMOBundle(profile: profile, deviceID: id, identityKey: bundle.identityKey, signedPreKeyID: bundle.signedPreKeyID,
                        signedPreKey: bundle.signedPreKey, signedPreKeySignature: bundle.signedPreKeySignature, preKeys: bundle.preKeys)
    }
    private static func wire(_ bundle: XMPPOMEMOBundle, _ id: UInt32) -> XMPPOMEMOBundle {
        XMPPOMEMOBundle(profile: bundle.profile, deviceID: id, identityKey: bundle.identityKey, signedPreKeyID: bundle.signedPreKeyID,
                        signedPreKey: bundle.signedPreKey, signedPreKeySignature: bundle.signedPreKeySignature, preKeys: bundle.preKeys)
    }
}

// What a server can answer about the device in one version, and the user comparing the keys that wait for them.
private enum Step: String, CaseIterable {
    case modernReal, modernForged, modernHidden, legacyReal, legacyForged, legacyHidden, legacyMoved, review
}

private struct Chat {
    let owner: String
    let real: Keys, forged: Keys
    var state: AccountEncryptionState

    // Bob is verified and his other device never changes; `owner` has the device under test, in a chat in OMEMO 2.
    init(owner: String, real: Keys, forged: Keys, other: Keys, proven: Bool) {
        self.owner = owner; self.real = real; self.forged = forged
        state = AccountEncryptionState(engines: [:])
        for (keys, holder) in [(other, bob), (real, owner)] {
            for bundle in [keys.legacy, keys.modern] { state.observe(bundle, owner: holder, profile: bundle.profile, id: bundle.deviceID, at: .distantPast) }
        }
        for device in state.devices where device.profile == .modern {
            state.decide(.verified, about: device)
            if proven || device.deviceID == 1 { state.noteProof(of: device) }
        }
        state.profiles[bob] = .modern
    }

    private mutating func publish(_ bundle: XMPPOMEMOBundle?, _ profile: XMPPOMEMOProfile) {
        for (index, device) in state.devices.enumerated() where device.jid == owner && device.profile == profile && device.deviceID != 1 {
            state.devices[index].active = false
        }
        if let bundle { state.observe(bundle, owner: owner, profile: profile, id: bundle.deviceID, at: .distantPast) }
    }

    mutating func take(_ step: Step) {
        switch step {
        case .modernReal: publish(real.modern, .modern)
        case .modernForged: publish(forged.modern, .modern)
        case .modernHidden: publish(nil, .modern)
        case .legacyReal: publish(real.legacy, .legacy)
        case .legacyForged: publish(forged.legacy, .legacy)
        case .legacyHidden: publish(nil, .legacy)
        case .legacyMoved: publish(real.moved(to: 8), .legacy)
        case .review:
            for device in state.devices where device.active && device.trust == .undecided {
                state.decide(device.identity == forged.identity ? .rejected : .verified, about: device)
            }
        }
        state.profiles[bob] = state.version(account: me, peer: bob, announced: true)
    }

    var summary: [String] { state.devices.map { "\($0.id) \($0.active) \($0.trust) \($0.identityChanged)" } + state.verifiedBefore.sorted() }
    var asks: Bool { !state.withheldDevices(account: me, peer: bob).isEmpty }
}

// Three changes in any order; what they left behind is put back after each.
@Test(arguments: [(bob, true), (bob, false), (me, true), (me, false)])
func noOrderOfListChangesTakesAVerifiedChatToLegacyUnasked(owner: String, proven: Bool) throws {
    let start = Chat(owner: owner, real: try Keys(7), forged: try Keys(7), other: try Keys(1), proven: proven)
    #expect(start.asks != proven)
    var seen: Set = [start.summary], open: [(Chat, [Step])] = [(start, [])]
    while let (chat, path) = open.popLast() {
        for step in Step.allCases where path.count < 3 {
            var next = chat
            next.take(step)
            guard seen.insert(next.summary).inserted else { continue }
            try #require(next.state.profiles[bob] == .modern, "Fell back after \((path + [step]).map(\.rawValue))")
            open.insert((next, path + [step]), at: 0)
        }
        var restored = chat
        for step in [Step.modernReal, .legacyReal, .review] { restored.take(step) }
        let recipients = try? restored.state.directRecipients(account: me, peer: bob, .modern).map(\.deviceID).sorted()
        #expect(restored.asks != proven && recipients == (proven ? [1, 7] : nil), "Put back after \(path.map(\.rawValue))")
    }
}

// A chat that never was in OMEMO 2 has nothing to lose, also with a verified device that publishes it and can't read it.
@Test func aVerifiedDeviceNotKnownToReadOMEMO2NeitherStartsNorAsksInLegacy() throws {
    var chat = Chat(owner: bob, real: try Keys(7), forged: try Keys(7), other: try Keys(1), proven: false)
    for current in [XMPPOMEMOProfile.legacy, nil] {
        chat.state.profiles[bob] = current
        #expect(chat.state.version(account: me, peer: bob, announced: true) == .legacy)
    }
}

// Removing one's own device rejects every key seen under its ID, also the real one when a server swapped it in legacy.
@Test func removingAnOwnDeviceWithASwappedKeyStillAsks() throws {
    let real = try Keys(7), forged = try Keys(7), other = try Keys(1)
    var state = AccountEncryptionState(engines: [:])
    func see(_ keys: XMPPOMEMOBundle, of owner: String) { state.observe(keys, owner: owner, profile: keys.profile, id: keys.deviceID, at: .distantPast) }
    for (keys, owner) in [(other, bob), (real, me)] { [keys.legacy, keys.modern].forEach { see($0, of: owner) } }
    for device in state.devices where device.profile == .modern {
        if device.jid == bob { state.decide(.verified, about: device) }
        state.noteProof(of: device)
    }
    state.profiles[bob] = .modern
    see(forged.legacy, of: me)
    see(real.moved(to: 8), of: me)
    let shown = try #require(state.devices.first { $0.identity == forged.identity })
    for profile in [XMPPOMEMOProfile.legacy, .modern] { state.retire(shown, from: profile) }
    #expect(state.devices.contains { $0.deviceID == 8 && $0.trust.permitsEncryption })
    #expect(state.version(account: me, peer: bob, announced: true) == .modern)
    #expect(state.withheldDevices(account: me, peer: bob).map(\.deviceID) == [7])
}

// A lower decision about a verified device does not make the chat forget it, unproven as the device is.
@Test(arguments: [DeviceTrust.accepted, .rejected]) func aVerifiedDeviceStaysRememberedAfterALowerDecision(trust: DeviceTrust) throws {
    var chat = Chat(owner: bob, real: try Keys(7), forged: try Keys(7), other: try Keys(1), proven: false)
    let device = try #require(chat.state.devices.first { $0.deviceID == 7 && $0.profile == .modern })
    chat.state.decide(trust, about: device)
    if trust == .rejected { chat.state.decide(.accepted, about: device) }
    chat.take(.modernHidden)
    #expect(chat.asks && chat.state.profiles[bob] == .modern)
}
