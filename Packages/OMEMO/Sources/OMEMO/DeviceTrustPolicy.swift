import Foundation
import MessageStore
import OMEMOCrypto
import XMPPProtocol

// A new device is trusted automatically until the user verified one of its owner's devices. A changed key always waits.
// Both OMEMO versions of a device share one identity, so a decision holds in both; a rejection, under any device ID.
extension AccountEncryptionState {
    mutating func settleTrust() {
        for index in devices.indices where devices[index].trust == .undecided {
            let device = devices[index], trust = settledTrust(of: device)
            devices[index].trust = trust
            // An earlier version did not compare the two OMEMO versions' keys.
            if trust == .undecided, device.active, !keepsIdentity(device) { devices[index].identityChanged = true }
        }
    }

    private func keepsIdentity(_ device: EncryptionDevice) -> Bool {
        let identity = device.identity
        return devices.allSatisfy { $0.jid != device.jid || $0.deviceID != device.deviceID || $0.identity == identity }
    }

    private func settledTrust(of device: EncryptionDevice) -> DeviceTrust {
        let identity = device.identity
        let records = devices.filter { $0.jid == device.jid && $0.deviceID == device.deviceID }
        let others = records.filter { $0.profile != device.profile }
        if let twin = others.last(where: { $0.identity == identity }) {
            if twin.trust == .rejected { return .rejected }
            // The decision must be later than every key this version had: a key that returns is a changed key.
            let replaced = records.filter { $0.profile == device.profile && $0.id != device.id }
            if twin.trust.permitsEncryption, others.last?.id == twin.id,
               replaced.allSatisfy({ key in others.contains { $0.identity == key.identity } }) { return twin.trust }
        }
        if devices.contains(where: { $0.jid == device.jid && $0.trust == .rejected && $0.identity == identity }) { return .rejected }
        guard !device.identityChanged, keepsIdentity(device), !verifiedOwners.contains(device.jid) else { return .undecided }
        return .automatic
    }

    // The last record is the key seen most recently, the only one encrypted to.
    mutating func observe(_ bundle: XMPPOMEMOBundle, owner: String, profile: XMPPOMEMOProfile, id: UInt32, at date: Date) {
        let records = devices.filter { $0.jid == owner && $0.deviceID == id }
        let last = records.last { $0.profile == profile }
        let known = records.first { $0.profile == profile && $0.identityKey == bundle.identityKey }
        var device = known ?? EncryptionDevice(jid: owner, profile: profile, deviceID: id, identityKey: bundle.identityKey, trust: .undecided,
                                               active: true, identityChanged: false)
        if known == nil { device.addedAt = records.first { $0.identity == device.identity }.map(\.addedAt) ?? date }
        // Without a key of its own, this version compares with the other one's.
        if last.map({ $0.id != device.id }) ?? records.contains(where: { $0.identity != device.identity }) {
            device.identityChanged = true
            if device.trust == .verified, profile == .modern { verifiedBefore.insert(device.id) }
            if device.trust != .rejected { device.trust = .undecided }
        }
        device.active = true
        for index in devices.indices where devices[index].jid == owner && devices[index].profile == profile && devices[index].deviceID == id {
            devices[index].active = false
        }
        devices.removeAll { $0.id == device.id }
        if device.trust == .undecided {
            devices.append(device)
            device.trust = settledTrust(of: device)
            devices.removeLast()
        }
        devices.append(device)
        bundles[device.id] = bundle
    }

    // Every key seen under the ID goes, and the selected one in the other version too, whose list may still have to change.
    mutating func retire(_ device: EncryptionDevice, from profile: XMPPOMEMOProfile) {
        for index in devices.indices where devices[index].jid == device.jid && devices[index].profile == profile
            && devices[index].deviceID == device.deviceID {
            devices[index].active = false
            change(index, to: .rejected)
        }
        decide(.rejected, about: device)
    }

    private mutating func change(_ index: Int, to trust: DeviceTrust) {
        let device = devices[index]
        if device.trust == .verified, trust != .verified, device.profile == .modern { verifiedBefore.insert(device.id) }
        devices[index].trust = trust
    }

    // Losing the verified device leaves its owner guarded. Accepting a waiting one ends that, unless another still waits.
    mutating func decide(_ trust: DeviceTrust, about device: EncryptionDevice) {
        for index in devices.indices where devices[index].jid == device.jid && devices[index].identity == device.identity
            && (trust == .rejected || devices[index].deviceID == device.deviceID) { change(index, to: trust) }
        let owned = devices.filter { $0.jid == device.jid }
        if owned.contains(where: { $0.trust == .verified }) {
            verifiedOwners.insert(device.jid)
            guard trust == .verified else { return }
            // The user did not see the others beside the verified one: a server may have hidden them until now.
            let listed = owned.filter { $0.active && $0.profile == device.profile }
            for index in devices.indices where devices[index].jid == device.jid && devices[index].trust == .automatic {
                let other = devices[index]
                if !listed.contains(where: { $0.deviceID == other.deviceID && $0.identity == other.identity }) { devices[index].trust = .undecided }
            }
        } else if trust == .accepted, device.trust == .undecided, !owned.contains(where: { $0.active && $0.trust == .undecided }) {
            verifiedOwners.remove(device.jid)
        }
    }
}

extension EncryptionDevice {
    // Equal in both versions for one device, unlike `identityKey`, whose encoding differs.
    var identity: Data { (try? OMEMOEngine.fingerprintBytes(for: identityKey, profile: profile.crypto)) ?? identityKey }
}

extension DeviceTrust {
    var latitude: Int {
        switch self {
        case .rejected: 0
        case .undecided: 1
        case .automatic: 2
        case .accepted: 3
        case .verified: 4
        }
    }
}

extension OMEMOService {
    func waitsForUser(_ message: XMPPEncryptedMessage, account: String, state: AccountEncryptionState) async throws -> Bool {
        let device = state.devices.last { $0.jid == bare(message.from) && $0.profile == message.envelope.profile
                                          && $0.deviceID == message.envelope.senderDeviceID }
        return try await reasonToHold(message, from: device, account: account, state: state) == .trustPending
    }

    // Why a message is kept before its sender's keys are looked up or anything is opened.
    func reasonToHold(_ message: XMPPEncryptedMessage, from device: EncryptionDevice?, account: String,
                      state: AccountEncryptionState) async throws -> PendingEncryptedReason? {
        if device?.trust == .undecided { return .trustPending }
        if try await waitsForAcceptance(message, from: device, account: account, state: state) { return .trustPending }
        return device == nil ? .keysPending : nil
    }

    // Opening a stranger's message answers it with key material, and a lookup tells their server that it arrived. A group
    // member gets key material anyway, and their empty message may repair the session their group messages need.
    func waitsForAcceptance(_ message: XMPPEncryptedMessage, from device: EncryptionDevice?, account: String,
                            state: AccountEncryptionState) async throws -> Bool {
        let sender = bare(message.from)
        guard sender != account, device?.trust != .rejected else { return false }
        if message.envelope.payload == nil {
            if device != nil, !message.envelope.keys.contains(where: \.keyExchange) { return false }
            if try await sharesGroup(with: sender, account: account, state: state) { return false }
        }
        return try await !store.takesPart(accountID: account, chatID: sender)
    }
}
