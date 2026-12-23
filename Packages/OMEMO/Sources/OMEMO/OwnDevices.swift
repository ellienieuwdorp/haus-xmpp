import Foundation
import MessageStore
import XMPPProtocol

// Trust is stored per device record (owner, version, device ID, identity key) and every chat addresses the account's
// own active devices of its version, so one decision about an own device applies to every chat.
extension OMEMOService {
    /// Both OMEMO versions, from storage only; this installation's device is never listed.
    public func ownDevices(account: String) async throws -> [EncryptionDevice] {
        let (_, state) = try await load(account)
        return try ownDevices(state, account: account)
    }

    /// Fetches both versions' device lists and bundles and stores them as a chat refresh does, without choosing a
    /// version for any chat. A new device or a changed key is stored `.undecided`; nothing is trusted here.
    /// Fetching happens outside the gate so decrypts and seals do not wait behind the round trips.
    public func refreshOwnDevices(account: String, transport: any OMEMOTransport) async throws -> [EncryptionDevice] {
        let (_, snapshot) = try await load(account)
        var lookups = DeviceLookups(transport: transport, connection: nil)
        await lookups.ask(lists: listLookups([account]))
        var wanted: [DeviceLookups.Bundle] = []
        for profile in XMPPOMEMOProfile.allCases {
            let skipping = try await skippedOwnDevices(snapshot, account: account, profile: profile)
            wanted += try validatedDevices(lookups.list(account, profile) ?? []).filter { !skipping.contains($0) }
                .map { DeviceLookups.Bundle(owner: account, deviceID: $0, profile: profile) }
        }
        await lookups.ask(bundles: wanted)
        try Task.checkCancellation()
        let answers = lookups
        return try await gate.run { try await self.mergeOwnDevicesLocked(answers, account: account) }
    }

    private func mergeOwnDevicesLocked(_ lookups: DeviceLookups, account: String) async throws -> [EncryptionDevice] {
        let (revision, old) = try await load(account)
        var state = old
        for profile in XMPPOMEMOProfile.allCases {
            // Without a published list, or with one emptied alone, the stored devices stay as they are.
            guard let ids = try lookups.answeredList(account, profile) else { continue }
            // Read again under the gate: a device reclaimed since the fetch was not asked and is kept as stored until the
            // next refresh.
            let skipping = try await skippedOwnDevices(state, account: account, profile: profile)
            _ = try await mergeAdvertised(ids, of: DeviceLookups.List(owner: account, profile: profile), skipping: skipping, into: &state) {
                lookups.asked(account, $0, profile) ? try lookups.bundle(account, $0, profile) : nil
            }
            state.notePublishedLabels(lookups.labels(account, profile), of: account)
        }
        try await save(state, revision: revision, account: account)
        return try ownDevices(state, account: account)
    }

    // No published list is no proof that a device left it.
    func ownList(account: String, profile: XMPPOMEMOProfile, transport: any OMEMOTransport) async throws -> XMPPOMEMODeviceList {
        guard let list = try await transport.publishedOMEMODeviceList(for: account, profile: profile) else { throw OMEMOError.unavailable }
        _ = try validatedDevices(list.devices)
        return list
    }

    // Own devices given up by `startOver` and not seen reclaimed stay out of review while a list still names them.
    func skippedOwnDevices(_ state: AccountEncryptionState, account: String,
                                   profile: XMPPOMEMOProfile) async throws -> Set<UInt32> {
        let retired = try await store.retiredOwnDevices(accountID: account, profile: profile.rawValue, statuses: [.pending, .removed])
        return retired.union([try localDeviceID(state, profile)])
    }

    private func ownDevices(_ state: AccountEncryptionState, account: String) throws -> [EncryptionDevice] {
        var local: [XMPPOMEMOProfile: UInt32] = [:]
        for profile in [XMPPOMEMOProfile.legacy, .modern] { local[profile] = try localDeviceID(state, profile) }
        return state.devices.filter { $0.jid == account && $0.deviceID != local[$0.profile] }
    }
}
