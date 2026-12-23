import MessageStore
import XMPPProtocol

public protocol OMEMORetractionTransport: OMEMOTransport {
    /// Succeeds when nothing is published under `deviceID`.
    func retractOMEMOBundle(deviceID: UInt32, profile: XMPPOMEMOProfile) async throws
}
extension XMPPClient: OMEMORetractionTransport {}

extension OMEMOService {
    func expectRetraction(of removed: EncryptionDevice) async throws {
        let (revision, old) = try await load(removed.jid)
        var state = old
        for device in old.devices where device.jid == removed.jid && device.deviceID == removed.deviceID && device.fingerprint == removed.fingerprint {
            state.retiredBundles[device.profile.rawValue, default: []].insert(device.deviceID)
        }
        try await save(state, revision: revision, account: removed.jid)
    }

    // The devices an identity created for `account` replaces.
    func bundlesToRetract(account: String, replacing deviceID: UInt32? = nil) async throws -> [String: Set<UInt32>] {
        var result: [String: Set<UInt32>] = [:]
        for profile in XMPPOMEMOProfile.allCases {
            result[profile.rawValue] = try await store.retiredOwnDevices(accountID: account, profile: profile.rawValue, statuses: [.pending, .removed])
                .union([deviceID].compactMap { $0 })
        }
        return result
    }

    /// Retracts the bundles of own devices that were removed or replaced. Call once per connection, after `initialize`
    /// published the device lists. A device taken out of them on this connection waits for the next: still in use, it lists
    /// itself again and keeps its bundle. What fails also waits. No network call holds the operation gate.
    public func retractRetiredBundles(account: String, transport: any OMEMORetractionTransport) async throws {
        defer { justUnlisted = [] }
        for profile in XMPPOMEMOProfile.allCases {
            guard let retired = try await load(account).1.retiredBundles[profile.rawValue], !retired.isEmpty else { continue }
            let listed = try await ownList(account: account, profile: profile, transport: transport).devices
            // Still to be taken out of the list, after another client put it back.
            let pending = try await store.retiredOwnDevices(accountID: account, profile: profile.rawValue, statuses: [.pending])
            var settled = retired.intersection(listed).subtracting(pending)
            for deviceID in retired.subtracting(listed).subtracting(justUnlisted).sorted() {
                try Task.checkCancellation()
                do {
                    try await transport.retractOMEMOBundle(deviceID: deviceID, profile: profile)
                    settled.insert(deviceID)
                } catch XMPPIQError.stanza {
                    // Refused; the next connection asks again.
                }
            }
            let done = settled
            if !done.isEmpty { try await gate.run { try await self.forgetRetiredBundles(done, profile: profile, account: account) } }
        }
    }

    private func forgetRetiredBundles(_ deviceIDs: Set<UInt32>, profile: XMPPOMEMOProfile, account: String) async throws {
        let (revision, old) = try await load(account)
        var state = old
        state.retiredBundles[profile.rawValue]?.subtract(deviceIDs)
        try await save(state, revision: revision, account: account)
    }
}
