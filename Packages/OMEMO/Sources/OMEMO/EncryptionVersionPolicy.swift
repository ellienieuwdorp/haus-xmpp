import Foundation
import XMPPProtocol

struct DeviceVersions: Equatable {
    let isPeers: Bool
    let legacy: DeviceTrust?
    let modern: DeviceTrust?
    var proven = true
}

// A direct chat sends in OMEMO 2 when every trusted device in it, own ones included, is known to read it. A trusted device that reads
// only legacy OMEMO takes the chat there; one that waits for review or is rejected never does.
enum EncryptionVersionPolicy {
    // `settled` is false while an answer about some device or list is missing: then nothing changes.
    static func version(current: XMPPOMEMOProfile?, devices: [DeviceVersions], settled: Bool) -> XMPPOMEMOProfile {
        let peer = devices.filter(\.isPeers)
        let readsLegacy = peer.contains { $0.legacy?.permitsEncryption == true }
        let readsModern = peer.contains { $0.modern != nil && $0.modern != .rejected }
        guard settled || current == nil else { return current ?? .legacy }
        guard readsLegacy else {
            if readsModern { return .modern }
            return current ?? (peer.contains { $0.legacy == .undecided } ? .legacy : .modern)
        }
        guard readsModern else { return .legacy }
        let trusted = devices.filter { $0.legacy?.permitsEncryption == true }
        if trusted.contains(where: { $0.modern == nil || $0.modern == .rejected }) { return .legacy }
        // The device publishes another key in OMEMO 2 than the trusted one: neither a reason to ask nor to change.
        if !settled || trusted.contains(where: { $0.modern == .undecided }) { return current ?? .legacy }
        return trusted.allSatisfy(\.proven) ? .modern : .legacy
    }
}

extension AccountEncryptionState {
    // A withheld device counts as one that reads OMEMO 2, whatever is published in its place.
    func deviceVersions(account: String, peer: String, withheld: [EncryptionDevice]) -> [DeviceVersions] {
        Set([account, peer]).sorted().flatMap { owner in
            let active = devices.filter { $0.jid == owner && $0.active }, held = withheld.filter { $0.jid == owner }.map(\.identity)
            return Set(active.map(\.deviceID)).sorted().map { id in
                func record(_ profile: XMPPOMEMOProfile) -> EncryptionDevice? { active.last { $0.deviceID == id && $0.profile == profile } }
                let legacy = record(.legacy), modern = record(.modern), isHeld = legacy.map { held.contains($0.identity) } ?? false
                return DeviceVersions(isPeers: owner == peer, legacy: legacy?.trust, modern: isHeld ? legacy?.trust : modern?.trust,
                                      proven: isHeld || modern.map(isProven) ?? false)
            }
        }
    }

    // `announced`: the own OMEMO 2 list names this device, so others can answer in it.
    func version(account: String, peer: String, announced: Bool) -> XMPPOMEMOProfile {
        let current = profiles[peer], withheld = withheldDevices(account: account, peer: peer)
        // Only a chat in OMEMO 2 can lose it; a new one may start in it with devices known to read it.
        if current == .legacy ? !withheld.isEmpty : current == nil && !withheld.allSatisfy(isProven) { return .legacy }
        let answered = awaitingKeys.isDisjoint(with: Set([account, peer]).flatMap { [Self.listKey($0, .modern), Self.legacyOnlyKey($0)] })
        return EncryptionVersionPolicy.version(current: current, devices: deviceVersions(account: account, peer: peer, withheld: withheld),
                                               settled: answered && (announced || current == .modern))
    }

    func legacyOnlyDevices(account: String, peer: String) -> [EncryptionDevice] {
        devices.filter { device in
            device.active && device.profile == .legacy && (device.jid == account || device.jid == peer)
                && !devices.contains { $0.active && $0.profile == .modern && $0.jid == device.jid && $0.deviceID == device.deviceID }
        }
    }

    func unconfirmedDevices(account: String, peer: String) -> [EncryptionDevice] {
        let listed = devices.filter { $0.active && $0.profile == .modern && isProven($0) }
        return devices.filter { device in
            device.active && device.profile == .legacy && device.trust.permitsEncryption && (device.jid == account || device.jid == peer)
                && !listed.contains { $0.jid == device.jid && $0.deviceID == device.deviceID }
        }
    }

    // One that reads only legacy OMEMO and waits for review holds an OMEMO 2 chat, as any new device would.
    func directRecipients(account: String, peer: String, _ profile: XMPPOMEMOProfile) throws -> [EncryptionDevice] {
        let recipients = devices.filter { $0.profile == profile && $0.active && ($0.jid == peer || $0.jid == account) }
        let others = profile == .modern ? legacyOnlyDevices(account: account, peer: peer) : []
        guard !(recipients + others).contains(where: { $0.trust == .undecided }) else { throw OMEMOError.trustRequired }
        if profile == .modern, !withheldDevices(account: account, peer: peer).isEmpty { throw OMEMOError.versionChoiceRequired }
        return recipients.filter { $0.trust.permitsEncryption }
    }
}
