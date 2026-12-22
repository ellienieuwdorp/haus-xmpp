import MessagingCore
import OMEMO
import XMPPProtocol

extension AppModel {
    var ownDeviceReview: [OwnDeviceCandidate] { OwnDeviceReview.candidates(ownDevices).filter(\.waits) }

    var ownDeviceNotices: [OwnDeviceCandidate] { OwnDeviceReview.candidates(ownDevices).filter { !$0.waits } }

    func acknowledgeOwnDevices(_ notices: [OwnDeviceCandidate]) async {
        for notice in notices { await decideOwnDevice(notice, trust: .accepted) }
    }

    // A 1:1 chat's sending then waits only on the account's own devices, so the card must not name the contact.
    var encryptionReviewIsOwnDevice: Bool {
        guard let chat = encryptionOverviewChatID, !isGroup(chat), let overview = encryptionOverview(for: chat) else { return false }
        let undecided = overview.devices.filter { $0.profile == overview.profile && $0.active && $0.trust == .undecided }
        return !undecided.isEmpty && undecided.allSatisfy { $0.jid == accountID }
    }

    // This installation's device per OMEMO version, read without touching the shown chat's overview, which a Mac
    // inspector may be showing at the same time. Nil when the account changed or the transport went meanwhile.
    func ownIdentity() async -> [OwnIdentity]? {
        guard transportWanted, !quiescing, !isDemo, let encryption = engine.encryption, !accountID.isEmpty else { return nil }
        engine.activeOperations += 1
        defer { engine.activeOperations -= 1 }
        let account = accountID, token = engine.generation
        var identities: [OwnIdentity] = []
        for profile in [XMPPOMEMOProfile.modern, .legacy] {
            let identity = try? await encryption.localIdentity(account: account, profile: profile)
            guard engine.generation == token, accountID == account else { return nil }
            if let identity { identities.append(OwnIdentity(profile: profile, deviceID: identity.deviceID, fingerprint: identity.fingerprint)) }
        }
        return identities
    }
}
