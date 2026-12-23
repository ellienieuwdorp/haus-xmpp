import Foundation
import MessageStore
import XMPPProtocol
import OMEMOCrypto

public enum DeviceTrust: String, Sendable {
    /// `automatic` is the policy's own choice (`DeviceTrustPolicy.swift`); the user made every other but `undecided`.
    case undecided, automatic, accepted, verified, rejected
    public var permitsEncryption: Bool { self == .automatic || self == .accepted || self == .verified }
}

extension EncryptionDevice {
    /// One of `account`'s own devices that the user rejected: group sends leave it out instead of waiting, as 1:1 chats
    /// do. Other members' rejected devices are not covered and keep holding the group.
    public func isLeftOutOfGroups(account: String) -> Bool { jid == account && trust == .rejected }
}

public struct EncryptionDevice: Identifiable, Sendable, Equatable {
    public var id: String { "\(jid)|\(profile.rawValue)|\(deviceID)|\(identityKey.map { String(format: "%02x", $0) }.joined())" }
    public let jid: String
    public let profile: XMPPOMEMOProfile
    public let deviceID: UInt32
    public let identityKey: Data
    public var trust: DeviceTrust
    public var active: Bool
    public var identityChanged: Bool
    /// When this key was first seen; nil for one an earlier version stored.
    public var addedAt: Date?
    /// Public for sample data and app tests. A value made here changes nothing stored: trust is only ever set through
    /// `OMEMOService.setTrust` by the identifier of a stored record.
    public init(jid: String, profile: XMPPOMEMOProfile, deviceID: UInt32, identityKey: Data, trust: DeviceTrust,
                active: Bool, identityChanged: Bool, addedAt: Date? = nil) {
        self.jid = jid; self.profile = profile; self.deviceID = deviceID; self.identityKey = identityKey
        self.trust = trust; self.active = active; self.identityChanged = identityChanged
        self.addedAt = addedAt
    }
    public var fingerprint: String {
        guard let bytes = try? OMEMOEngine.fingerprintBytes(for: identityKey, profile: profile.crypto) else { return "Invalid identity" }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

extension EncryptionDevice: Codable {
    enum CodingKeys: String, CodingKey { case jid, profile, deviceID, identityKey, trust, automatic, active, identityChanged, addedAt }

    // A reader without automatic trust fails on a trust it does not know, so it is stored as undecided beside a key such a
    // reader ignores: it asks about the device.
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(jid, forKey: .jid)
        try values.encode(profile, forKey: .profile)
        try values.encode(deviceID, forKey: .deviceID)
        try values.encode(identityKey, forKey: .identityKey)
        try values.encode((trust == .automatic ? .undecided : trust).rawValue, forKey: .trust)
        if trust == .automatic { try values.encode(true, forKey: .automatic) }
        try values.encode(active, forKey: .active)
        try values.encode(identityChanged, forKey: .identityChanged)
        try values.encodeIfPresent(addedAt, forKey: .addedAt)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let stored = DeviceTrust(rawValue: try values.decode(String.self, forKey: .trust)) else {
            throw DecodingError.dataCorruptedError(forKey: .trust, in: values, debugDescription: "Unknown trust")
        }
        let automatic = try values.decodeIfPresent(Bool.self, forKey: .automatic) ?? false
        self.init(jid: try values.decode(String.self, forKey: .jid), profile: try values.decode(XMPPOMEMOProfile.self, forKey: .profile),
                  deviceID: try values.decode(UInt32.self, forKey: .deviceID), identityKey: try values.decode(Data.self, forKey: .identityKey),
                  trust: stored == .undecided && automatic ? .automatic : stored, active: try values.decode(Bool.self, forKey: .active),
                  identityChanged: try values.decode(Bool.self, forKey: .identityChanged),
                  addedAt: try values.decodeIfPresent(Date.self, forKey: .addedAt))
    }
}

public struct EncryptionOverview: Sendable {
    public let profile: XMPPOMEMOProfile
    public let localDeviceID: UInt32
    public let localFingerprint: String
    /// The selected version's devices of both owners (the recipients of new messages), any that reads only legacy OMEMO
    /// and holds an OMEMO 2 chat for review, then those of the other version whose retained incoming ciphertext for this
    /// chat waits on their trust decision.
    public let devices: [EncryptionDevice]
    /// Some device of either owner is published only in the other OMEMO version. Informational: sending goes ahead
    /// to the devices of this version.
    public let hasIncompatibleDevices: Bool
    /// Per owner, advertised device IDs that exist only in the other version and will not receive these messages.
    public var otherVersionOnlyDevices: [String: Int] = [:]
    /// Per owner, advertised device IDs whose bundle could not be fetched; they cannot be reviewed or messaged.
    public var unavailableDevices: [String: Int] = [:]
    public var advertisedDevices: [String: Int] = [:]
    /// A device refresh for this peer has completed, so an empty or unusable device list is an answer rather than
    /// "not fetched yet".
    public var isPeerKnown = false
    /// Listed devices, not rejected, that read only legacy OMEMO: a trusted one keeps the chat in it.
    public var legacyOnlyDevices: [EncryptionDevice] = []
    /// Trusted devices that keep a chat in legacy OMEMO: those that read only it, and those not known to read OMEMO 2.
    public var unconfirmedDevices: [EncryptionDevice] = []
    /// OMEMO 2 devices, known from before, that can't be sent to in it now while their legacy OMEMO stays, when someone is
    /// verified: a chat in OMEMO 2 waits for them, or for `OMEMOService.useOlderEncryption`.
    public var withheldDevices: [EncryptionDevice] = []
    /// The peer's new devices wait for a decision, because the user verified one of theirs before.
    public var holdsNewDevices = false

    public init(profile: XMPPOMEMOProfile, localDeviceID: UInt32, localFingerprint: String, devices: [EncryptionDevice],
                hasIncompatibleDevices: Bool = false, isPeerKnown: Bool = false) {
        self.profile = profile; self.localDeviceID = localDeviceID; self.localFingerprint = localFingerprint; self.devices = devices
        self.hasIncompatibleDevices = hasIncompatibleDevices; self.isPeerKnown = isPeerKnown
    }

    /// New messages go to this device, or wait for a decision about it.
    public func concernsSending(_ device: EncryptionDevice) -> Bool {
        device.profile == profile || legacyOnlyDevices.contains { $0.id == device.id }
    }
    public var needsTrust: Bool { devices.contains { concernsSending($0) && $0.active && $0.trust == .undecided } }
    public var needsVersionChoice: Bool { profile == .modern && !withheldDevices.isEmpty }
    /// Messages sent in the other version are held until one of these devices is decided.
    public var needsIncomingReview: Bool { devices.contains { !concernsSending($0) && $0.active && $0.trust == .undecided } }
}

public enum OMEMOError: Error, Equatable, Sendable, LocalizedError {
    case unavailable, noDevices, trustRequired, identityChanged, notForThisDevice
    /// Sending waits for devices in `EncryptionOverview.withheldDevices`.
    case versionChoiceRequired
    /// Sending waits for a server to say which devices of the account or the contact read only legacy OMEMO.
    case listUnanswered(isOwn: Bool)
    /// Group members, by address, with no keys or with a device that reads only the other OMEMO version.
    case membersWithoutKeys([String])
    /// Permanently unreadable here (a trusted device's ciphertext failed to decrypt, or keys addressed this device
    /// ambiguously). Thrown only after the durable outcome exists; nothing is retained for review.
    case undecryptable
    case invalidContent, stateUnavailable, unsupportedProfile, concurrentChange, recipientSetChanged, cannotRetireCurrentDevice, unsupportedEncryptedReactions, unsupportedMessageUpdate
    /// `startOver` was asked to discard state this key can still open. Nothing was discarded.
    case stateReadable
    public var errorDescription: String? {
        switch self {
        case .unsupportedEncryptedReactions: "Private reactions require OMEMO 2 and an authenticated message reference. Nothing was sent unencrypted."
        case .unsupportedMessageUpdate: "This message can't be unsent or edited from here. Nothing was sent unencrypted."
        case .cannotRetireCurrentDevice: "This device cannot be removed while it is in use."
        case .unavailable: "Encryption is not ready. Connect to finish setting it up."
        case .noDevices: "No encryption keys were found. The address may be wrong, or encryption isn’t set up there yet. Messages are sent once it is."
        case .membersWithoutKeys: "Some members can’t receive encrypted messages yet. Messages are sent once they can."
        case .trustRequired: "Review the encryption devices before sending or opening messages."
        case .versionChoiceRequired: "Newer encryption is missing for a device. Choose in the chat whether to wait."
        case .listUnanswered(let isOwn): "Messages wait until \(isOwn ? "your" : "their") server answers."
        case .identityChanged: "A device’s encryption identity changed. Compare its new fingerprint before continuing."
        case .notForThisDevice: "This message was not encrypted for this device."
        case .undecryptable: "This message could not be decrypted on this device."
        case .invalidContent: "This encrypted message could not be authenticated."
        case .stateUnavailable: "Encryption keys are unavailable. No new identity has been created."
        case .unsupportedProfile: "These devices do not share the selected encryption version."
        case .recipientSetChanged: "The recipient devices changed after this message was encrypted. Start a new message to include the current devices."
        case .concurrentChange: "Encryption state changed. Please try again."
        case .stateReadable: "This device can still read its encryption keys. Nothing was reset."
        }
    }
}

struct AccountEncryptionState: Codable {
    var format = 1
    var engines: [String: Data]
    var devices: [EncryptionDevice] = []
    var profiles: [String: XMPPOMEMOProfile] = [:]
    var bundles: [String: XMPPOMEMOBundle] = [:]
    var incompatiblePeers: [String: Bool] = [:]
    var pendingBundlePublications: Set<String> = []
    var groupRooms: [String: [String]] = [:]
    // Of these, the rooms that put the account out.
    var removedRooms: Set<String> = []
    // By version, device IDs of this account that left its list and whose bundles are still to be retracted.
    var retiredBundles: [String: Set<UInt32>] = [:]
    // Contacts whose device list is gone while devices it named are still stored, each with the connection that first
    // found it gone (empty when unknown).
    var unlisted: [String: String] = [:]
    // Owners with a listed device that a message needs keys for while its lookup went unanswered.
    var awaitingKeys: Set<String> = []
    // When a device's message could not be read, by device record, and the last repair tried, by device.
    var brokenSessions: [String: Date] = [:]
    var repairAttempts: [String: Date] = [:]
    // Owners the user verified a device of. Kept apart from the devices: a server that withdraws or replaces the verified
    // one must not get another trusted automatically.
    var verifiedOwners: Set<String> = []
    // Updates queued while their chat was in OMEMO 2 (`PrivateUpdates.swift`).
    var privateUpdates: Set<String> = []
    // OMEMO 2 device records the user verified before a changed key or a lower decision.
    var verifiedBefore: Set<String> = []
    // OMEMO 2 device records known to read what is sent in it (`ModernProof.swift`). Nil until `load` seeds it.
    var provenDevices: Set<String>?
    init(engines: [String: Data]) { self.engines = engines; provenDevices = [] }
    enum CodingKeys: String, CodingKey {
        case retiredBundles
        case format, engines, devices, profiles, bundles, incompatiblePeers, pendingBundlePublications, groupRooms, unlisted, awaitingKeys
        case brokenSessions, repairAttempts, verifiedOwners, removedRooms, privateUpdates, verifiedBefore, provenDevices
    }
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        format = try values.decode(Int.self, forKey: .format)
        engines = try values.decode([String: Data].self, forKey: .engines)
        devices = try values.decodeIfPresent([EncryptionDevice].self, forKey: .devices) ?? []
        profiles = try values.decodeIfPresent([String: XMPPOMEMOProfile].self, forKey: .profiles) ?? [:]
        bundles = try values.decodeIfPresent([String: XMPPOMEMOBundle].self, forKey: .bundles) ?? [:]
        incompatiblePeers = try values.decodeIfPresent([String: Bool].self, forKey: .incompatiblePeers) ?? [:]
        pendingBundlePublications = try values.decodeIfPresent(Set<String>.self, forKey: .pendingBundlePublications) ?? []
        groupRooms = try values.decodeIfPresent([String: [String]].self, forKey: .groupRooms) ?? [:]
        retiredBundles = try values.decodeIfPresent([String: Set<UInt32>].self, forKey: .retiredBundles) ?? [:]
        unlisted = try values.decodeIfPresent([String: String].self, forKey: .unlisted) ?? [:]
        awaitingKeys = try values.decodeIfPresent(Set<String>.self, forKey: .awaitingKeys) ?? []
        brokenSessions = try values.decodeIfPresent([String: Date].self, forKey: .brokenSessions) ?? [:]
        repairAttempts = try values.decodeIfPresent([String: Date].self, forKey: .repairAttempts) ?? [:]
        removedRooms = try values.decodeIfPresent(Set<String>.self, forKey: .removedRooms) ?? []
        privateUpdates = try values.decodeIfPresent(Set<String>.self, forKey: .privateUpdates) ?? []
        verifiedBefore = try values.decodeIfPresent(Set<String>.self, forKey: .verifiedBefore) ?? []
        provenDevices = try values.decodeIfPresent(Set<String>.self, forKey: .provenDevices)
        // A version that does not write this key keeps the rejected devices, whose owners may have been in it.
        verifiedOwners = try values.decodeIfPresent(Set<String>.self, forKey: .verifiedOwners)
            ?? Set(devices.filter { $0.trust == .rejected }.map(\.jid))
        verifiedOwners.formUnion(devices.filter { $0.trust == .verified }.map(\.jid))
        normalizeOwners()
        settleTrust()
    }

    // Stored state may name owners and rooms unnormalised. Engine session addresses stay opaque (another spelling
    // gets a fresh session); an entry colliding with a normal-form one yields to it, except that the stricter trust
    // decision of the two holds.
    private mutating func normalizeOwners() {
        func normal(_ jid: String) -> String { JID.normalizedBare(jid) ?? jid }
        guard devices.contains(where: { normal($0.jid) != $0.jid }) || profiles.keys.contains(where: { normal($0) != $0 })
                || incompatiblePeers.keys.contains(where: { normal($0) != $0 }) || verifiedOwners.contains(where: { normal($0) != $0 })
                || groupRooms.contains(where: { normal($0.key) != $0.key || $0.value.contains { normal($0) != $0 } }) else { return }
        var seen = Set(devices.filter { normal($0.jid) == $0.jid }.map(\.id))
        func moved(_ device: EncryptionDevice) -> EncryptionDevice {
            EncryptionDevice(jid: normal(device.jid), profile: device.profile, deviceID: device.deviceID, identityKey: device.identityKey,
                             trust: device.trust, active: device.active, identityChanged: device.identityChanged, addedAt: device.addedAt)
        }
        let strictest = Dictionary(grouping: devices.map(moved), by: \.id).compactMapValues { $0.min { $0.trust.latitude < $1.trust.latitude } }
        devices = devices.compactMap { device in
            var moved = moved(device)
            if let stricter = strictest[moved.id], stricter.trust.latitude < moved.trust.latitude {
                (moved.trust, moved.identityChanged) = (stricter.trust, stricter.identityChanged)
            }
            guard normal(device.jid) != device.jid else { return moved }
            guard seen.insert(moved.id).inserted else { return nil }
            if bundles[moved.id] == nil { bundles[moved.id] = bundles[device.id] }
            bundles[device.id] = nil
            return moved
        }
        func rekeyed<Value>(_ map: [String: Value]) -> [String: Value] {
            map.filter { normal($0.key) == $0.key }.merging(map.map { (normal($0.key), $0.value) }) { kept, _ in kept }
        }
        profiles = rekeyed(profiles)
        incompatiblePeers = rekeyed(incompatiblePeers)
        verifiedOwners = Set(verifiedOwners.map(normal))
        removedRooms = Set(removedRooms.map(normal))
        groupRooms = rekeyed(groupRooms).mapValues { members in members.map(normal).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } } }
    }
}

extension XMPPOMEMOProfile {
    var crypto: CryptoProfile { self == .legacy ? .legacy : .modern }
}

// Serializes one logical operation across awaits. SQLite revision checks fence other coordinators and processes;
// no network operation runs inside a SQL transaction.
actor OperationGate {
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func run<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        if held { await withCheckedContinuation { waiters.append($0) } }
        held = true
        defer {
            if waiters.isEmpty { held = false }
            else { waiters.removeFirst().resume() }
        }
        try Task.checkCancellation()
        return try await work()
    }
}

public struct EncryptionPreparation: Sendable {
    /// Sealed and claimable now: messages, or every update kind (plain wire or envelope).
    public let messageIDs: Set<String>
    public let blockedChats: [String: String]
    let failure: OMEMOError?
    /// Files queued as a reply but sealed without it because their chat fell back to legacy OMEMO. The stored
    /// quote is dropped too; the caller tells the user.
    public var droppedReplies: Set<String> = []
    /// Messages and corrections sealed without their queued link preview after a legacy fallback. The stored
    /// preview is dropped too, so the sender's bubble shows what the peer got.
    public var droppedLinkPreviews: Set<String> = []
    /// Messages failed because their recipient's address takes none, or reactions and unsends that would now go out readable.
    public var failed: [RejectedOutgoing] = []
}

/// What the transport must write for one claimed update, re-validated against current trust.
public enum PreparedUpdate: Sendable, Equatable {
    case encrypted(to: String, envelope: XMPPOMEMOEnvelope)
    case group(room: String, envelope: XMPPOMEMOEnvelope, members: [String])
    /// The exact plain stanza is the sealed wire; the serializer is deterministic for these inputs.
    case plainReaction(to: String, targetID: String, reactions: [String])
    case plainRetraction(to: String, targetID: String)
    case plainReceipt(to: String, targetID: String, kind: MessageContent.Receipt.Kind)
}
