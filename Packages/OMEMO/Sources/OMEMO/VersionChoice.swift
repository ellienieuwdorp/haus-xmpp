import Foundation
import XMPPProtocol

// A server can make a device unusable in OMEMO 2, by its list, keys or label, to move a chat with someone verified to legacy
// OMEMO. Such a device keeps its key; a client that truly reads only legacy OMEMO comes with a new one.
extension AccountEncryptionState {
    // Trusted devices once proven or verified in OMEMO 2, whatever changed since. Own ones count: the user's server can hide them.
    func withheldDevices(account: String, peer: String) -> [EncryptionDevice] {
        let readers = devices.filter { $0.profile == .legacy && $0.active && $0.trust.permitsEncryption && ($0.jid == peer || $0.jid == account) }
        guard readers.contains(where: { $0.jid == peer }) else { return [] }
        return readers.filter { verifiedOwners.contains($0.jid) || verifiedOwners.contains(peer) }.compactMap { reader in
            let identity = reader.identity
            guard let known = devices.last(where: { $0.jid == reader.jid && $0.profile == .modern
                && (isProven($0) || wasVerified($0)) && $0.identity == identity }) else { return nil }
            let isUsable = known.deviceID == reader.deviceID && known.active && known.trust != .rejected
                && (known.trust == .undecided || isProven(known))
            return isUsable ? nil : known
        }
    }

    private func wasVerified(_ device: EncryptionDevice) -> Bool { device.trust == .verified || verifiedBefore.contains(device.id) }
}

extension OMEMOService {
    /// The user's answer to `EncryptionOverview.needsVersionChoice`: this chat uses legacy OMEMO until every device can be
    /// sent to in OMEMO 2 again. `shown` are the devices the user was told about, by ID; throws when there are more.
    public func useOlderEncryption(account: String, peer: String, shown: Set<String>) async throws {
        try await gate.run {
            let (revision, old) = try await self.load(account)
            var state = old
            let withheld = Set(state.withheldDevices(account: account, peer: peer).map(\.id))
            guard state.profiles[peer] == .modern, !withheld.isEmpty else { return }
            guard withheld.isSubset(of: shown) else { throw OMEMOError.concurrentChange }
            state.profiles[peer] = .legacy
            try await self.save(state, revision: revision, account: account)
        }
    }
}
