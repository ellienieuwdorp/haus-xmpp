import Foundation
import MessageStore
import OMEMOCrypto
import XMPPProtocol

extension OMEMOService {
    func refreshLocked(account: String, peer: String, profile requested: XMPPOMEMOProfile?,
                       transport: any OMEMOTransport, updateSelection: Bool = true) async throws -> EncryptionOverview {
        let (revision, old) = try await load(account)
        var state = old
        let owners = Array(Set([account, peer])).sorted()
        let reading = await transport.omemoDeviceEpoch().map { DeviceFreshness.Reading(epoch: $0, at: freshDevices.now()) }
        var lookups = DeviceLookups(transport: transport, connection: reading?.epoch.session)
        let selected = requested ?? state.profiles[peer], versions = requested.map { [$0] } ?? XMPPOMEMOProfile.allCases
        var known: [DeviceLookups.Bundle] = []
        for version in versions { known += try await advertisedLookups(owners, account: account, profile: version, state: state) }
        await lookups.ask(lists: listLookups(owners), bundles: known)
        try lookups.requireReachable(peer, account: account)
        await lookups.ask(bundles: try await listedLookups(owners, account: account, profiles: versions, lookups: lookups, state: state))
        // The chat's own version must be answered. The other one counts only once all of it is: until then nothing changes.
        var profile = try selected ?? ((lookups.list(peer, .legacy) ?? []).isEmpty ? .modern : .legacy)
        var answers = [profile: try await mergeRefreshed(owners, account: account, profile: profile, lookups: lookups, into: &state)]
        if requested == nil {
            let other: XMPPOMEMOProfile = profile == .legacy ? .modern : .legacy
            var both = state
            do {
                answers[other] = try await mergeRefreshed(owners, account: account, profile: other, lookups: lookups, into: &both)
                state = both
                state.awaitLegacyOnly(answers[.legacy]?.awaited ?? [:], lookups, of: owners)
                profile = state.version(account: account, peer: peer, announced: answers[.modern]?.announced == true)
            } catch is CancellationError { throw CancellationError() } catch {
                // The other version's records stay as they were.
                for owner in owners where state.missesLegacyList(of: owner, lookups) { state.awaitingKeys.insert(AccountEncryptionState.legacyOnlyKey(owner)) }
            }
        }
        var refreshed = answers[profile] ?? RefreshedOwners()
        // One that reads only legacy OMEMO and waits for review or is rejected is not passed over by accident.
        if profile == .modern {
            for device in state.legacyOnlyDevices(account: account, peer: peer) where !device.trust.permitsEncryption {
                refreshed.otherVersionOnly[device.jid] = refreshed.otherVersionOnly[device.jid].flatMap { $0 > 1 ? $0 - 1 : nil }
            }
        }
        let peerAdvertises = answers.values.contains { ($0.advertised[peer] ?? 0) > 0 }
        let incompatible = !refreshed.otherVersionOnly.isEmpty
        // An empty probe (offline server, missing node) must not pin a version the peer never published.
        if updateSelection, selected != nil || peerAdvertises { state.profiles[peer] = profile }
        if updateSelection { state.incompatiblePeers[peer] = incompatible }
        try await save(state, revision: revision, account: account)
        if let reading, await transport.omemoDeviceEpoch()?.isUnchanged(since: reading.epoch) == true {
            for (version, answer) in answers { freshDevices.record(owners, account: account, profile: version, reading: reading, refreshed: answer) }
        }
        var result = try overview(state, account: account, peer: peer, profileOverride: profile, incompatibleOverride: incompatible,
                                  waiting: try await waitingDevices(state, account: account, peer: peer, sending: profile))
        result.unavailableDevices = refreshed.unavailable
        result.advertisedDevices = refreshed.advertised
        result.otherVersionOnlyDevices = refreshed.otherVersionOnly
        return result
    }

    func overview(_ state: AccountEncryptionState, account: String, peer: String, profileOverride: XMPPOMEMOProfile? = nil,
                  incompatibleOverride: Bool? = nil, waiting: [EncryptionDevice]) throws -> EncryptionOverview {
        let profile = profileOverride ?? state.profiles[peer] ?? .legacy
        let local = try engine(state, profile)
        let legacyOnly = state.legacyOnlyDevices(account: account, peer: peer)
        // One waiting for review holds an OMEMO 2 chat.
        let holding = profile == .modern ? legacyOnly.filter { $0.trust == .undecided } : []
        let fingerprint = try OMEMOEngine.fingerprintBytes(for: local.identityKey, profile: profile.crypto).map { String(format: "%02x", $0) }.joined()
        var result = EncryptionOverview(profile: profile, localDeviceID: local.deviceID, localFingerprint: fingerprint,
                                        devices: state.devices.filter { $0.profile == profile && ($0.jid == peer || $0.jid == account) }
                                            + holding + waiting.filter { device in !holding.contains { $0.id == device.id } },
                                        hasIncompatibleDevices: incompatibleOverride ?? state.incompatiblePeers[peer] ?? false)
        // Only a completed refresh stores devices, a pinned version or an incompatibility answer.
        result.isPeerKnown = state.incompatiblePeers[peer] != nil || state.profiles[peer] != nil || state.devices.contains { $0.jid == peer }
        result.holdsNewDevices = state.verifiedOwners.contains(peer)
        result.legacyOnlyDevices = legacyOnly.filter { $0.trust != .rejected }
        result.unconfirmedDevices = state.unconfirmedDevices(account: account, peer: peer)
        result.withheldDevices = profile == .modern ? state.withheldDevices(account: account, peer: peer) : []
        return result
    }

    // Incoming messages decrypt in the version they were sent in, so other-version devices holding retained
    // ciphertext must be reviewable from this chat. Read from retained envelopes, never from content.
    func waitingDevices(_ state: AccountEncryptionState, account: String, peer: String,
                        sending profile: XMPPOMEMOProfile) async throws -> [EncryptionDevice] {
        var result: [EncryptionDevice] = []
        for sender in Set([peer, account]).sorted() {
            for item in try await store.pendingEncryptedIncoming(accountID: account, sender: sender) {
                // Group envelopes have their own shape and never decode here.
                guard let retained = try? JSONDecoder().decode(RetainedEnvelope.self, from: item.wire),
                      retained.envelope.profile != profile,
                      sender == peer || retained.to.map(bare) == peer,
                      let device = state.devices.last(where: { $0.jid == sender && $0.profile == retained.envelope.profile
                                                               && $0.deviceID == retained.envelope.senderDeviceID }),
                      !device.trust.permitsEncryption, !result.contains(where: { $0.id == device.id }) else { continue }
                result.append(device)
            }
        }
        return result
    }
}
