import Foundation
import MessageStore
import OMEMO
import XMPPProtocol

extension AppModel {
    // The samples have no encryption store; `-demo-devices`, `-demo-older-encryption` and `-demo-hidden-device` (Debug) give Alex's chat devices to show.
    func shownOverview(for chatID: String) -> EncryptionOverview? {
        #if DEBUG
        if isDemo, chatID == DemoSamples.alex {
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("-demo-devices") { return OwnDeviceReview.sampleOverview(account: accountID, peer: chatID) }
            if arguments.contains("-demo-hidden-device") { return OwnDeviceReview.sampleHiddenOverview(account: accountID, peer: chatID) }
            if arguments.contains("-demo-older-encryption") { return OwnDeviceReview.sampleOlderOverview(account: accountID, peer: chatID) }
        }
        #endif
        return encryptionOverview(for: chatID)
    }
}

#if DEBUG
extension DemoSamples {
    // Alex got a device that reads only older encryption between these two.
    static func writeOlderEncryption(to store: MessageStore, morning: Date) async throws {
        guard ProcessInfo.processInfo.arguments.contains("-demo-older-encryption") else { return }
        for (index, sample) in [("modern", "See you at the café at ten?"), ("legacy", "I’ll bring the map.")].enumerated() {
            let id = "sample-older-\(index)"
            try await store.insertMessage(StoredMessage(id: id, accountID: account, chatID: alex, senderID: account, body: sample.1,
                                                        sentAt: morning.addingTimeInterval(60 + Double(index)), isOutgoing: true,
                                                        encryptionProfile: sample.0, wireID: id))
        }
    }
}

extension OwnDeviceReview {
    static let sampleRoom = "trail@rooms.preview.local"

    static func sampleNotice(account: String) -> [EncryptionDevice] {
        [device(account, 48213, 0, .automatic, .legacy), device(account, 48213, 0, .automatic)]
    }

    static func sampleDevices(account: String) -> [EncryptionDevice] {
        sampleNotice(account: account) + [device(account, 1907, 1, .undecided, changed: true)]
    }

    static func sampleGroupDevices(account: String) -> [EncryptionDevice] {
        [device(account, 48213, 1, .accepted), device(DemoSamples.alex, 5120, 0, .verified),
         device(DemoSamples.alex, 977, 1, .accepted, active: false), device(DemoSamples.maya, 20417, 0, .undecided, changed: true)]
    }

    static func sampleOverview(account: String, peer: String) -> EncryptionOverview {
        var overview = EncryptionOverview(profile: .modern, localDeviceID: 31337,
                                          localFingerprint: sampleIdentities[0].modern.map { String(format: "%02x", $0) }.joined(),
                                          devices: [device(peer, 5120, 0, .verified),
                                                    device(peer, 30962, 1, .automatic, added: Date(timeIntervalSinceNow: -86_400)),
                                                    device(peer, 20417, 0, .undecided, changed: true), device(account, 48213, 1, .accepted)],
                                          isPeerKnown: true)
        overview.holdsNewDevices = true
        return overview
    }

    static func sampleOlderOverview(account: String, peer: String) -> EncryptionOverview {
        let older = device(peer, 30962, 1, .automatic, .legacy, added: Date(timeIntervalSinceNow: -3_600))
        var overview = EncryptionOverview(profile: .legacy, localDeviceID: 31337,
                                          localFingerprint: sampleIdentities[0].modern.map { String(format: "%02x", $0) }.joined(),
                                          devices: [device(peer, 5120, 0, .automatic, .legacy), older], isPeerKnown: true)
        overview.legacyOnlyDevices = [older]
        overview.unconfirmedDevices = [older]
        return overview
    }

    static func sampleHiddenOverview(account: String, peer: String) -> EncryptionOverview {
        let hidden = device(peer, 5120, 0, .verified, active: false)
        var overview = EncryptionOverview(profile: .modern, localDeviceID: 31337,
                                          localFingerprint: sampleIdentities[0].modern.map { String(format: "%02x", $0) }.joined(),
                                          devices: [hidden, device(account, 48213, 1, .accepted)], isPeerKnown: true)
        overview.withheldDevices = [hidden]; overview.holdsNewDevices = true
        return overview
    }

    private static func device(_ owner: String, _ id: UInt32, _ identity: Int, _ trust: DeviceTrust, _ profile: XMPPOMEMOProfile = .modern,
                               active: Bool = true, changed: Bool = false, added: Date? = nil) -> EncryptionDevice {
        let keys = sampleIdentities[identity]
        return EncryptionDevice(jid: owner, profile: profile, deviceID: id, identityKey: profile == .legacy ? keys.legacy : keys.modern,
                                trust: trust, active: active, identityChanged: changed, addedAt: added)
    }
}
#endif
