import Foundation
import MessageStore
import OMEMOCrypto
import XMPPProtocol

extension OMEMOService {
    /// Checks this device's identity against the server. Both versions' lists and own bundles are read at once outside
    /// the operation gate; a bundle is published only when pending, missing or different, and a list rewritten only
    /// when it lacks this device or names a given-up ID.
    public func initialize(account: String, transport: any OMEMOTransport) async throws {
        let local = try await gate.run { try await self.prepareIdentityLocked(account: account) }
        async let legacy = observeOwnPublication(account: account, profile: .legacy, deviceID: local, transport: transport)
        async let modern = observeOwnPublication(account: account, profile: .modern, deviceID: local, transport: transport)
        let observed = [try await modern, try await legacy]
        try await gate.run { try await self.reconcileOwnPublicationsLocked(observed, account: account, deviceID: local, transport: transport) }
    }

    private func prepareIdentityLocked(account: String) async throws -> UInt32 {
        // A pass that fails before a version's bundle is confirmed (another identity under our ID, a timeout) leaves
        // that version unadvertised by `maintainLocalAdvertisement`.
        publishedBundles[account] = nil
        if try await store.encryptionState(accountID: account) == nil {
            // State under another spelling of this account is its identity: never create a second one beside it.
            guard try await !store.encryptionStateAccountIDs().contains(where: { bare($0) == bare(account) }) else { throw OMEMOError.stateUnavailable }
            // A device ID this account gave up (`startOver`) is never taken again.
            let deviceID = try Self.newDeviceID(avoiding: try await store.retiredOwnDevices(accountID: account))
            let legacy = try OMEMOEngine(profile: .legacy, deviceID: deviceID)
            let modern = try OMEMOEngine(profile: .modern, sharingIdentityWith: legacy)
            var state = AccountEncryptionState(engines: ["legacy": try legacy.snapshot(), "modern": try modern.snapshot()])
            state.retiredBundles = try await bundlesToRetract(account: account)
            try await store.saveEncryptionState(accountID: account, expectedRevision: nil, data: encode(state, account: account))
        }
        let (_, identityState) = try await load(account)
        let legacyIdentity = try engine(identityState, .legacy)
        let modernIdentity = try engine(identityState, .modern)
        let legacyFingerprint = try OMEMOEngine.fingerprintBytes(for: legacyIdentity.identityKey, profile: .legacy)
        let modernFingerprint = try OMEMOEngine.fingerprintBytes(for: modernIdentity.identityKey, profile: .modern)
        guard legacyFingerprint == modernFingerprint, legacyIdentity.deviceID == modernIdentity.deviceID else {
            // Both profiles share one identity per device ID. Fail closed otherwise; never repair by silently
            // replacing a published identity or prepared ciphertext.
            throw OMEMOError.stateUnavailable
        }
        // Kept in plain text so the device can still be retired if the wrapping key is ever lost.
        try await store.recordEncryptionDeviceID(accountID: account, deviceID: legacyIdentity.deviceID)
        for profile in [XMPPOMEMOProfile.legacy, .modern] {
            let (revision, old) = try await load(account)
            var state = old
            let engine = try engine(state, profile)
            if try engine.rotateSignedPreKeyIfNeeded() {
                state.engines[profile.rawValue] = try engine.snapshot()
                try await save(state, revision: revision, account: account)
            }
        }
        return legacyIdentity.deviceID
    }

    private struct OwnPublication: Sendable {
        let profile: XMPPOMEMOProfile
        let list: XMPPOMEMODeviceList
        let bundle: Result<XMPPOMEMOBundle?, any Error>
    }

    private func observeOwnPublication(account: String, profile: XMPPOMEMOProfile, deviceID: UInt32,
                                       transport: any OMEMOTransport) async throws -> OwnPublication {
        async let bundle: Result<XMPPOMEMOBundle?, any Error> = {
            do { return .success(try await transport.fetchOMEMOBundle(for: account, deviceID: deviceID, profile: profile)) }
            catch XMPPIQError.stanza(condition: "item-not-found") { return .success(nil) }
            catch { return .failure(error) }
        }()
        let list = try await transport.publishedOMEMODeviceList(for: account, profile: profile) ?? XMPPOMEMODeviceList(devices: [])
        _ = try validatedDevices(list.devices)
        return OwnPublication(profile: profile, list: list, bundle: await bundle)
    }

    private func reconcileOwnPublicationsLocked(_ observed: [OwnPublication], account: String, deviceID: UInt32,
                                                transport: any OMEMOTransport) async throws {
        // Either version's mismatch fails closed before anything is written in the other.
        for publication in observed { _ = try await verifyOwnPublicationLocked(publication, account: account, deviceID: deviceID) }
        for publication in observed { try await publishOwnBundleLocked(publication, account: account, deviceID: deviceID, transport: transport) }
        // A device listed in legacy OMEMO alone, even briefly, takes chats there: added to OMEMO 2 first, removed from it last.
        for publication in observed where !publication.list.devices.contains(deviceID) {
            _ = try await maintainLocalAdvertisementLocked(account: account, profile: publication.profile, transport: transport, removingRetired: false)
        }
        var stillListed: Set<UInt32> = []
        for publication in observed.reversed() {
            stillListed = try await settleOwnListLocked(publication, account: account, transport: transport, keeping: stillListed)
        }
    }

    private typealias Verified = (state: AccountEncryptionState, engine: OMEMOEngine, published: XMPPOMEMOBundle?)

    private func verifyOwnPublicationLocked(_ observed: OwnPublication, account: String, deviceID: UInt32) async throws -> Verified {
        let (_, state) = try await load(account)
        let engine = try engine(state, observed.profile)
        // Only a reset replaces the identity, and it runs under the lease with transport work stopped.
        guard engine.deviceID == deviceID else { throw OMEMOError.concurrentChange }
        let listed = observed.list.devices.contains(deviceID)
        let published: XMPPOMEMOBundle?
        switch observed.bundle {
        case .success(let bundle): published = bundle
        // Listed, any failure but item-not-found is not proof of absence and fails unchanged; unlisted, ours goes over it.
        case .failure(let error): if listed { throw error } else { published = nil }
        }
        if listed, let published, published.identityKey != (try engine.identityKey) { throw OMEMOError.identityChanged }
        return (state, engine, published)
    }

    private func publishOwnBundleLocked(_ observed: OwnPublication, account: String, deviceID: UInt32, transport: any OMEMOTransport) async throws {
        let profile = observed.profile
        let (state, engine, published) = try await verifyOwnPublicationLocked(observed, account: account, deviceID: deviceID)
        let local = wireBundle(try engine.bundle(), profile: profile)
        let pending = state.pendingBundlePublications.contains(profile.rawValue)
        // Missing, older (a consumed prekey, a rotated signed prekey) or another identity's under an unlisted ID.
        if pending || published != local { try await transport.publishOMEMOBundle(local) }
        publishedBundles[account, default: []].insert(profile)
        guard pending else { return }
        let (publishedRevision, publishedOld) = try await load(account)
        var cleared = publishedOld
        cleared.pendingBundlePublications.remove(profile.rawValue)
        try await save(cleared, revision: publishedRevision, account: account)
    }

    // Returns the given-up IDs this version still lists.
    private func settleOwnListLocked(_ observed: OwnPublication, account: String, transport: any OMEMOTransport,
                                     keeping: Set<UInt32>) async throws -> Set<UInt32> {
        let profile = observed.profile, local = try engine(try await load(account).1, profile)
        let retired = try await store.retiredOwnDevices(accountID: account, profile: profile.rawValue, statuses: [.pending])
        let lacksLabel = observed.list.devices.contains(local.deviceID) && !carriesOwnLabel(observed.list, local, profile)
        if lacksLabel || !retired.isDisjoint(with: observed.list.devices) {
            // The list changes: another client may have registered since it was read, so it is read again first.
            return try await maintainLocalAdvertisementLocked(account: account, profile: profile, transport: transport, removingRetired: true, keeping: keeping)
        }
        var removed = try await store.retiredOwnDevices(accountID: account, profile: profile.rawValue, statuses: [.removed])
        try await reclaimListed(observed.list.devices, account: account, profile: profile, removed: &removed)
        return []
    }

    // `removingRetired` (connection setup only, so it never trades publications with a restored old installation)
    // also drops `pending` given-up IDs. A `removed` ID listed again becomes `reclaimed` and is left alone. Removal is
    // best effort: an ID still listed after three tries, returned here, stays `pending` for the next connection.
    func maintainLocalAdvertisementLocked(account: String, profile: XMPPOMEMOProfile, transport: any OMEMOTransport,
                                          removingRetired: Bool, keeping: Set<UInt32> = []) async throws -> Set<UInt32> {
        let (_, state) = try await load(account)
        let local = try engine(state, profile)
        var pending = try await store.retiredOwnDevices(accountID: account, profile: profile.rawValue, statuses: [.pending]).subtracting(keeping)
        var removed = try await store.retiredOwnDevices(accountID: account, profile: profile.rawValue, statuses: [.removed])
        var localListed = false, left: Set<UInt32> = []
        for _ in 0..<3 {
            var list = try await readOwnDevices(account: account, profile: profile, transport: transport, removed: &removed)
            let latest = list.devices
            localListed = latest.contains(local.deviceID)
            let removing = removingRetired ? pending.intersection(latest) : []
            // A server that drops labels gets one per connection, not one per change of the list.
            let labelled = carriesOwnLabel(list, local, profile)
            if localListed, removing.isEmpty, labelled || !removingRetired { return [] }
            if !labelled { list.labels[local.deviceID] = try XMPPOMEMODeviceLabel(signedBy: local) }
            let wanted = Set(latest).subtracting(removing).union([local.deviceID])
            guard wanted.count <= 200 else { throw OMEMOError.invalidContent }
            list.devices = wanted.sorted()
            try await transport.publishOMEMODeviceList(list, replacing: latest, profile: profile)
            let confirmed = try await readOwnDevices(account: account, profile: profile, transport: transport, removed: &removed).devices
            let gone = removing.subtracting(confirmed)
            if !gone.isEmpty {
                try await store.advanceRetiredOwnDevices(accountID: account, profile: profile.rawValue, deviceIDs: gone, to: .removed)
                pending.subtract(gone)
                removed.formUnion(gone)
                justUnlisted.formUnion(gone)
            }
            localListed = confirmed.contains(local.deviceID)
            left = pending.intersection(confirmed)
            if localListed, !removingRetired || left.isEmpty { return [] }
        }
        if localListed { return left }
        throw OMEMOError.concurrentChange
    }

    private func readOwnDevices(account: String, profile: XMPPOMEMOProfile, transport: any OMEMOTransport,
                                removed: inout Set<UInt32>) async throws -> XMPPOMEMODeviceList {
        let list = try await transport.publishedOMEMODeviceList(for: account, profile: profile) ?? XMPPOMEMODeviceList(devices: [])
        try await reclaimListed(validatedDevices(list.devices), account: account, profile: profile, removed: &removed)
        return list
    }

    func carriesOwnLabel(_ list: XMPPOMEMODeviceList, _ local: OMEMOEngine, _ profile: XMPPOMEMOProfile) -> Bool {
        guard profile == .modern, let key = try? local.identityKey else { return true }
        return list.labels[local.deviceID]?.isSigned(with: key) == true
    }

    public func flushBundlePublications(account: String, transport: any OMEMOTransport) async throws {
        try await gate.run { try await self.flushBundlePublicationsLocked(account: account, transport: transport) }
    }

    func flushBundlePublicationsLocked(account: String, transport: any OMEMOTransport) async throws {
        let (_, initial) = try await load(account)
        for name in initial.pendingBundlePublications.sorted() {
            guard let profile = XMPPOMEMOProfile(rawValue: name) else { throw OMEMOError.stateUnavailable }
            let (revision, old) = try await load(account)
            let bundle = wireBundle(try engine(old, profile).bundle(), profile: profile)
            // Until `initialize` confirmed the server's bundle is ours, it may be another identity's.
            if publishedBundles[account]?.contains(profile) != true { try await refuseAnotherIdentity(than: bundle, account: account, transport: transport) }
            try await transport.publishOMEMOBundle(bundle)
            var state = old
            state.pendingBundlePublications.remove(name)
            try await save(state, revision: revision, account: account)
        }
    }

    private func refuseAnotherIdentity(than bundle: XMPPOMEMOBundle, account: String, transport: any OMEMOTransport) async throws {
        do {
            let published = try await transport.fetchOMEMOBundle(for: account, deviceID: bundle.deviceID, profile: bundle.profile)
            guard published.identityKey == bundle.identityKey else { throw OMEMOError.identityChanged }
        } catch XMPPIQError.stanza(condition: "item-not-found") {
            // Nothing is published under our device ID.
        }
    }

    func reclaimListed(_ list: [UInt32], account: String, profile: XMPPOMEMOProfile, removed: inout Set<UInt32>) async throws {
        let back = removed.intersection(list)
        guard !back.isEmpty else { return }
        try await store.advanceRetiredOwnDevices(accountID: account, profile: profile.rawValue, deviceIDs: back, to: .reclaimed)
        removed.subtract(back)
    }
}
