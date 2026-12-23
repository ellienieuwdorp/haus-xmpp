import Foundation
import OMEMOCrypto
import XMPPProtocol

// A refresh's lookups, asked together. Each answer, success or failure, is kept as returned and read in the refresh's
// own order, so validation and fatal failures are those of lookups asked one at a time.
struct DeviceLookups: Sendable {
    struct List: Hashable, Sendable {
        let owner: String
        let profile: XMPPOMEMOProfile
    }
    struct Bundle: Hashable, Sendable {
        let owner: String
        let deviceID: UInt32
        let profile: XMPPOMEMOProfile
    }

    // Below the client's limit of pending queries, which other work on the connection shares.
    static let width = 16

    let transport: any OMEMOTransport
    let connection: UUID?

    private var lists: [List: Result<XMPPOMEMODeviceList?, any Error>] = [:]
    private var bundles: [Bundle: Result<XMPPOMEMOBundle?, any Error>] = [:]

    func list(_ owner: String, _ profile: XMPPOMEMOProfile) throws -> [UInt32]? {
        guard let answer = lists[List(owner: owner, profile: profile)] else { throw OMEMOError.unavailable }
        return try answer.get()?.devices
    }

    func labels(_ owner: String, _ profile: XMPPOMEMOProfile) -> [UInt32: XMPPOMEMODeviceLabel] {
        (try? lists[List(owner: owner, profile: profile)]?.get())?.labels ?? [:]
    }

    func bundle(_ owner: String, _ deviceID: UInt32, _ profile: XMPPOMEMOProfile) throws -> XMPPOMEMOBundle? {
        guard let answer = bundles[Bundle(owner: owner, deviceID: deviceID, profile: profile)] else { throw OMEMOError.unavailable }
        return try answer.get()
    }

    // An owner who gave up encryption empties both lists. One emptied alone would change a chat's version, so it counts as
    // missing.
    func answeredList(_ owner: String, _ profile: XMPPOMEMOProfile) throws -> [UInt32]? {
        let published = try list(owner, profile)
        guard published?.isEmpty == true else { return published }
        do { return try list(owner, profile == .legacy ? .modern : .legacy)?.isEmpty == false ? nil : published } catch { return nil }
    }

    func asked(_ owner: String, _ deviceID: UInt32, _ profile: XMPPOMEMOProfile) -> Bool {
        bundles[Bundle(owner: owner, deviceID: deviceID, profile: profile)] != nil
    }

    // A bundle asked for a device the list no longer names is never read, so its failure cannot fail the refresh.
    mutating func ask(lists wanted: [List] = [], bundles wantedBundles: [Bundle] = []) async {
        let transport = transport
        enum Lookup: Sendable {
            case list(List)
            case bundle(Bundle)
        }
        enum Answer: Sendable {
            case list(List, Result<XMPPOMEMODeviceList?, any Error>)
            case bundle(Bundle, Result<XMPPOMEMOBundle?, any Error>)
        }
        var pending = wanted.filter { lists[$0] == nil }.map(Lookup.list) + wantedBundles.filter { bundles[$0] == nil }.map(Lookup.bundle)
        guard !pending.isEmpty else { return }
        pending.reverse()
        let answers = await withTaskGroup(of: Answer.self, returning: [Answer].self) { group in
            func start(_ lookup: Lookup) {
                group.addTask {
                    switch lookup {
                    case .list(let key):
                        do { return .list(key, .success(try await transport.publishedOMEMODeviceList(for: key.owner, profile: key.profile))) }
                        catch { return .list(key, .failure(error)) }
                    case .bundle(let key):
                        do {
                            return .bundle(key, .success(try await OMEMOService.availableBundle(owner: key.owner, deviceID: key.deviceID,
                                                                                             profile: key.profile, transport: transport)))
                        } catch { return .bundle(key, .failure(error)) }
                    }
                }
            }
            for _ in 0..<Self.width { if let next = pending.popLast() { start(next) } }
            var answers: [Answer] = []
            for await answer in group {
                answers.append(answer)
                if let next = pending.popLast() { start(next) }
            }
            return answers
        }
        for answer in answers {
            switch answer {
            case .list(let key, let result): lists[key] = result
            case .bundle(let key, let result): bundles[key] = result
            }
        }
    }
}

extension OMEMOService {
    struct RefreshedOwners {
        var advertised: [String: Int] = [:]
        var unavailable: [String: Int] = [:]
        var otherVersionOnly: [String: Int] = [:]
        // Some listed device's keys, or the list itself, did not come back.
        var incomplete: Set<String> = []
        // Of these, owners without a list who have no device in this version.
        var absent: Set<String> = []
        // Listed devices whose keys a message needs while their lookup went unanswered.
        var awaited: [String: Set<UInt32>] = [:]
        // The account's own list names this device.
        var announced = false
    }

    func listLookups(_ owners: [String]) -> [DeviceLookups.List] {
        owners.flatMap { owner in XMPPOMEMOProfile.allCases.map { DeviceLookups.List(owner: owner, profile: $0) } }
    }

    // Bundles of the devices stored as listed, asked beside the lists: an unchanged list then needs no second round.
    func advertisedLookups(_ owners: [String], account: String, profile: XMPPOMEMOProfile,
                           state: AccountEncryptionState) async throws -> [DeviceLookups.Bundle] {
        let skipped = try await skippedOwnDevices(state, account: account, profile: profile)
        return state.devices.filter { device in
            device.profile == profile && device.active && owners.contains(device.jid) && !(device.jid == account && skipped.contains(device.deviceID))
        }.map { DeviceLookups.Bundle(owner: $0.jid, deviceID: $0.deviceID, profile: profile) }
    }

    // Bundles of every device the lists name, in the given versions.
    func listedLookups(_ owners: [String], account: String, profiles: [XMPPOMEMOProfile], lookups: DeviceLookups,
                       state: AccountEncryptionState) async throws -> [DeviceLookups.Bundle] {
        var wanted: [DeviceLookups.Bundle] = []
        for profile in profiles {
            let skipped = try await skippedOwnDevices(state, account: account, profile: profile)
            for owner in owners {
                let ids = (try? validatedDevices(lookups.list(owner, profile) ?? [])) ?? []
                wanted += ids.filter { !(owner == account && skipped.contains($0)) }.map { DeviceLookups.Bundle(owner: owner, deviceID: $0, profile: profile) }
            }
        }
        return wanted
    }

    func mergeRefreshed(_ owners: [String], account: String, profile: XMPPOMEMOProfile, lookups: DeviceLookups,
                        into state: inout AccountEncryptionState) async throws -> RefreshedOwners {
        var lookups = lookups
        var result = RefreshedOwners()
        _ = try engine(state, profile)
        // Own devices given up by `startOver` are not offered for review while listed, unless reclaimed: then something
        // still holds the key and it is reviewed like any other device.
        let skipped = try await skippedOwnDevices(state, account: account, profile: profile)
        let otherProfile: XMPPOMEMOProfile = profile == .legacy ? .modern : .legacy
        var listed: [String: [UInt32]] = [:]
        for owner in owners {
            let published = try lookups.answeredList(owner, profile)
            if published == nil {
                result.incomplete.insert(owner)
                if state.keepsDevices(withoutListOf: owner, profile, account: account, connection: lookups.connection) { continue }
                result.absent.insert(owner)
            }
            let ids = try validatedDevices(published ?? [])
            guard ids.count <= 200 else { throw OMEMOError.invalidContent }
            listed[owner] = ids
            if owner == account { result.announced = try ids.contains(localDeviceID(state, profile)) }
            result.advertised[owner] = ids.count
            let otherIDs = (try? validatedDevices(lookups.list(owner, otherProfile) ?? [])) ?? []
            // Device IDs do not prove identity across profiles, so an other-version-only device is never encrypted to.
            // That is reported, not enforced: refusing to send would queue messages indefinitely.
            let onlyOther = Set(otherIDs).subtracting(ids).count
            if onlyOther > 0 { result.otherVersionOnly[owner] = onlyOther }
        }
        let wanted = owners.flatMap { owner in
            (listed[owner] ?? []).filter { !(owner == account && skipped.contains($0)) }
                .map { DeviceLookups.Bundle(owner: owner, deviceID: $0, profile: profile) }
        }
        await lookups.ask(bundles: wanted)
        try Task.checkCancellation()
        let answers = lookups
        var unanswered = false
        for owner in owners {
            guard let ids = listed[owner] else { continue }
            let merged = try await mergeAdvertised(ids, of: DeviceLookups.List(owner: owner, profile: profile),
                                                    skipping: owner == account ? skipped : [], into: &state) { id in
                try answers.bundle(owner, id, profile)
            }
            state.notePublishedLabels(answers.labels(owner, profile), of: owner)
            if merged.missing > 0 { result.unavailable[owner] = merged.missing }
            if merged.missing > 0 || merged.unanswered { result.incomplete.insert(owner) }
            result.awaited[owner] = merged.awaited
            if merged.unanswered { unanswered = true }
        }
        // A lost stream ends its lookups as if each had timed out.
        if unanswered, await lookups.transport.omemoDeviceEpoch()?.session != lookups.connection { throw OMEMOError.unavailable }
        return result
    }
}

extension OMEMOService {
    // Unlisted devices go inactive. `missing` counts listed devices without usable keys that were never seen before.
    func mergeAdvertised(_ ids: [UInt32], of list: DeviceLookups.List, skipping: Set<UInt32>, into state: inout AccountEncryptionState,
                         bundle: (UInt32) async throws -> XMPPOMEMOBundle?) async throws -> (missing: Int, unanswered: Bool, awaited: Set<UInt32>) {
        let owner = list.owner, profile = list.profile
        let key = AccountEncryptionState.listKey(owner, profile)
        state.unlisted[key] = nil
        state.awaitingKeys.remove(key)
        var missing = 0, unanswered = false, awaited: Set<UInt32> = []
        for index in state.devices.indices where state.devices[index].jid == owner && state.devices[index].profile == profile {
            state.devices[index].active = false
        }
        for id in ids where !skipping.contains(id) {
            let published: XMPPOMEMOBundle?
            do { published = try await bundle(id) }
            catch where Self.isUnanswered(error) {
                // A recipient without a session would miss the message, so sealing waits for its keys.
                if try !keepsStoredKey(owner: owner, deviceID: id, profile: profile, state: state) { awaited.insert(id) }
                published = nil
                unanswered = true
            }
            guard let bundle = published else {
                // A known device keeps its stored key; an unknown one cannot be reviewed yet and is only counted.
                if let index = state.devices.lastIndex(where: { $0.jid == owner && $0.profile == profile && $0.deviceID == id }) {
                    state.devices[index].active = true
                } else { missing += 1 }
                continue
            }
            state.observe(bundle, owner: owner, profile: profile, id: id, at: now())
        }
        if profile == .modern { state.olderAllowed.subtract(state.devices.filter(\.active).map(\.id)) }
        if !awaited.isEmpty { state.awaitingKeys.insert(key) }
        return (missing, unanswered, awaited)
    }

    // XEP-0060 §6.5.9: the server's answer about this node, which asking again does not change.
    static let refusals: Set<String> = ["item-not-found", "not-authorized", "not-allowed", "forbidden", "payment-required",
                                                "feature-not-implemented", "bad-request", "not-acceptable"]

    // Nil when the device has no usable keys: none published, refused, unreadable or failing verification.
    static func availableBundle(owner: String, deviceID: UInt32, profile: XMPPOMEMOProfile,
                                transport: any OMEMOTransport) async throws -> XMPPOMEMOBundle? {
        do {
            let bundle = try await transport.fetchOMEMOBundle(for: owner, deviceID: deviceID, profile: profile)
            do { try validateBundle(bundle, id: deviceID, profile: profile) } catch { return nil }
            return bundle
        } catch XMPPIQError.malformedResponse { return nil }
        catch XMPPIQError.stanza(let condition) where refusals.contains(condition) { return nil }
    }

    // The lookup of one device got no answer about it. Anything else, such as a cancelled refresh, fails them all.
    static func isUnanswered(_ error: any Error) -> Bool {
        switch error {
        case XMPPIQError.stanza, XMPPClientError.timedOut: true
        default: false
        }
    }

    // Whether a device can do without the answer: it has a session, or is not encrypted to before a review.
    func keepsStoredKey(owner: String, deviceID: UInt32, profile: XMPPOMEMOProfile, state: AccountEncryptionState) throws -> Bool {
        guard let known = state.devices.last(where: { $0.jid == owner && $0.profile == profile && $0.deviceID == deviceID }) else { return false }
        guard known.trust.permitsEncryption else { return true }
        return try !known.identityChanged && engine(state, profile).hasSession(with: DeviceAddress(jid: owner, deviceID: deviceID))
    }
}

extension AccountEncryptionState {
    // In `awaitingKeys`: the owner may have a device that reads nothing but legacy OMEMO, whose keys or list are awaited.
    static func legacyOnlyKey(_ owner: String) -> String { "legacy-only " + owner }

    // Whether a device that reads only legacy OMEMO may be on a list the server did not show: any, when it gave no answer,
    // and one beside those known, when it has no readable list. XEP-0060 refusals are answers.
    func missesLegacyList(of owner: String, _ lookups: DeviceLookups) -> Bool {
        let knowsSome = devices.contains { $0.jid == owner && $0.profile == .legacy && $0.active }
        do { return try lookups.list(owner, .legacy) == nil && knowsSome }
        catch XMPPIQError.malformedResponse { return knowsSome }
        catch XMPPIQError.stanza(let condition) { return !OMEMOService.refusals.contains(condition) }
        catch { return true }
    }

    mutating func awaitLegacyOnly(_ awaited: [String: Set<UInt32>], _ lookups: DeviceLookups, of owners: [String]) {
        for owner in owners {
            let modern = devices.filter { $0.jid == owner && $0.profile == .modern && $0.active }.map(\.deviceID)
            if awaited[owner, default: []].isSubset(of: modern), !missesLegacyList(of: owner, lookups) { awaitingKeys.remove(Self.legacyOnlyKey(owner)) }
            else { awaitingKeys.insert(Self.legacyOnlyKey(owner)) }
        }
    }

    static func listKey(_ owner: String, _ profile: XMPPOMEMOProfile) -> String { profile.rawValue + " " + owner }

    // XEP-0384 §5.5.2: only devices on the recipient's published list are encrypted to, and all of them should be.
    func requireDevices(of owners: [String], _ profile: XMPPOMEMOProfile) throws {
        let keys = owners.map { Self.listKey($0, profile) }
        guard keys.allSatisfy({ unlisted[$0] == nil }) else { throw OMEMOError.noDevices }
        guard awaitingKeys.isDisjoint(with: keys) else { throw XMPPClientError.timedOut }
    }

    func membersWithoutKeys(_ members: [String], account: String) -> [String] {
        members.filter { member in
            member != account && (unlisted[Self.listKey(member, .modern)] != nil
                || !devices.contains { $0.jid == member && $0.profile == .modern && $0.active })
        }
    }

    // No published list is a server's lapse or an owner who gave up OMEMO: a second connection that finds none decides,
    // and `requireDevices` holds messages meanwhile. The account's own list always names this device, so it can only lapse.
    mutating func keepsDevices(withoutListOf owner: String, _ profile: XMPPOMEMOProfile, account: String, connection: UUID?) -> Bool {
        if owner == account { return true }
        guard devices.contains(where: { $0.jid == owner && $0.profile == profile && $0.active }) else { return false }
        let key = Self.listKey(owner, profile)
        let first = unlisted[key] ?? "", current = connection?.uuidString ?? ""
        if !first.isEmpty, !current.isEmpty, first != current { return false }
        unlisted[key] = first.isEmpty ? current : first
        return true
    }
}
