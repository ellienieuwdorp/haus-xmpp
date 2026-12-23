import Foundation
import XMPPProtocol

// A server can take a device off its OMEMO 2 list alone, which would move a chat with someone the user verified to legacy
// OMEMO. Such a device keeps its ID and key; a client that truly reads only legacy OMEMO comes with a new key.
extension AccountEncryptionState {
    // An own device counts for a verified contact too: the user's server could hide it to the same end.
    func withheldDevices(account: String, peer: String) -> [EncryptionDevice] {
        guard devices.contains(where: { $0.jid == peer && $0.profile == .legacy && $0.active && $0.trust.permitsEncryption }) else { return [] }
        return legacyOnlyDevices(account: account, peer: peer).compactMap { device in
            guard device.trust.permitsEncryption, verifiedOwners.contains(device.jid) || verifiedOwners.contains(peer) else { return nil }
            let identity = device.identity
            return devices.last { $0.jid == device.jid && $0.profile == .modern && $0.deviceID == device.deviceID && $0.identity == identity
                && $0.trust.permitsEncryption && isProven($0) && !olderAllowed.contains($0.id) }
        }
    }
}

extension OMEMOService {
    /// The user's answer to `EncryptionOverview.needsVersionChoice`: this chat, and every other one that waits for the same
    /// devices, uses legacy OMEMO until they are listed for OMEMO 2 again.
    public func useOlderEncryption(account: String, peer: String) async throws {
        try await gate.run {
            let (revision, old) = try await self.load(account)
            var state = old
            let allowed = state.withheldDevices(account: account, peer: peer)
            guard !allowed.isEmpty else { return }
            let waiting = state.profiles.filter { $0.value == .modern && !state.withheldDevices(account: account, peer: $0.key).isEmpty }.keys
            state.olderAllowed.formUnion(allowed.map(\.id))
            for chat in waiting where state.withheldDevices(account: account, peer: chat).isEmpty { state.profiles[chat] = .legacy }
            try await self.save(state, revision: revision, account: account)
        }
    }
}
