import Foundation
import MessageStore
import OMEMOCrypto
import XMPPProtocol

extension AccountEncryptionState {
    static let repairInterval: TimeInterval = 24 * 60 * 60

    // A clock set back never holds a device back for longer.
    func mayRepair(_ device: EncryptionDevice, at date: Date) -> Bool {
        repairAttempts[device.repairKey].map { !(0..<Self.repairInterval).contains(date.timeIntervalSince($0)) } ?? true
    }

    mutating func noteRepairAttempt(_ device: EncryptionDevice, at date: Date) {
        repairAttempts = repairAttempts.filter { (0..<Self.repairInterval).contains(date.timeIntervalSince($0.value)) }
        repairAttempts[device.repairKey] = date
        brokenSessions[device.id] = nil
    }

    // Whoever repaired it. An older message says nothing about a session that broke since.
    mutating func sessionWorks(_ device: EncryptionDevice, sentAt: Date, content: Bool = false) {
        if content, device.profile == .modern { noteProof(of: device) }
        if let brokenAt = brokenSessions[device.id], brokenAt <= sentAt { brokenSessions[device.id] = nil }
        if let index = devices.firstIndex(where: { $0.id == device.id }) { devices[index].identityChanged = false }
    }
}

extension OMEMOService {
    /// False while old messages are read: they tell nothing about the sessions devices use now.
    @TaskLocal public static var requestsRepairs = true

    // Sends nothing, so the notification extension records requests too.
    func requestRepair(account: String, owner: String, deviceID: UInt32, profile: XMPPOMEMOProfile) async {
        guard Self.requestsRepairs, let (revision, old) = try? await load(account),
              let device = old.devices.last(where: { $0.jid == owner && $0.profile == profile && $0.deviceID == deviceID }),
              device.trust.permitsEncryption, old.brokenSessions[device.id] == nil, old.mayRepair(device, at: now()) else { return }
        var state = old
        state.brokenSessions[device.id] = now()
        // Safe to drop: the device's next message asks again.
        try? await save(state, revision: revision, account: account)
    }

    // A device that left this one out of a message may have lost its session.
    func recordUnaddressed(_ envelope: XMPPOMEMOEnvelope, _ placeholder: UnreadableMessage) async throws {
        guard try await store.recordUnreadableMessage(placeholder), placeholder.reason == .notForThisDevice else { return }
        await requestRepair(account: placeholder.accountID, owner: placeholder.senderID, deviceID: envelope.senderDeviceID, profile: envelope.profile)
    }

    /// Rebuilds the sessions that could not read a trusted device's message, with an empty message each, at most one
    /// attempt per device in 24 hours. Trust and identities never change. An owner who could not tell that this account
    /// is online waits until the user writes to them. `answers` tells whether the stream still answers after an error;
    /// when not, the rest waits. Returns how many messages it queued.
    public func repairBrokenSessions(account: String, joinedRooms: Set<String>, blocked: XMPPBlocklist, transport: any OMEMOTransport,
                                     answers: @Sendable (any Error) async -> Bool) async throws -> Int {
        let (_, state) = try await load(account)
        var queued = 0
        for (id, requestedAt) in state.brokenSessions.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            guard let device = state.repairableDevice(id), state.mayRepair(device, at: now()), !blocked.blocks(device.jid),
                  try await seesAccountOnline(device.jid, since: requestedAt, joinedRooms: joinedRooms, account: account, state: state),
                  try await repair(device, account: account, transport: transport, answers: answers) else { continue }
            queued += 1
        }
        return queued
    }

    private func seesAccountOnline(_ owner: String, since date: Date, joinedRooms: Set<String>, account: String,
                                   state: AccountEncryptionState) async throws -> Bool {
        if owner == account || state.groupRooms.contains(where: { joinedRooms.contains($0.key) && $0.value.contains(owner) }) { return true }
        return try await store.answersChat(accountID: account, chatID: owner, since: date)
    }

    // Stores nothing the owner published: new devices and keys wait for a refresh and its review.
    private func repair(_ device: EncryptionDevice, account: String, transport: any OMEMOTransport,
                        answers: @Sendable (any Error) async -> Bool) async throws -> Bool {
        var bundle: XMPPOMEMOBundle?
        do {
            if try await transport.publishedOMEMODevices(for: device.jid, profile: device.profile)?.contains(device.deviceID) == true {
                bundle = try await Self.availableBundle(owner: device.jid, deviceID: device.deviceID, profile: device.profile, transport: transport)
            }
        } catch {
            try Task.checkCancellation()
            // A lost stream answers nothing about the device.
            guard await answers(error) else { throw CancellationError() }
        }
        let published = bundle
        return try await gate.run { try await self.repairLocked(device.id, with: published, account: account) }
    }

    // The attempt counts whatever came back, so an owner without usable keys is asked once a day too.
    private func repairLocked(_ deviceID: String, with bundle: XMPPOMEMOBundle?, account: String) async throws -> Bool {
        let (revision, old) = try await load(account)
        // The device may have written, or lost its trust, meanwhile.
        guard old.brokenSessions[deviceID] != nil, let device = old.repairableDevice(deviceID), old.mayRepair(device, at: now()) else { return false }
        var state = old
        if let bundle, bundle.identityKey == device.identityKey, let control = try? rebuildSession(with: device, bundle: bundle, state: &state) {
            try await store.saveEncryptionState(accountID: account, expectedRevision: revision, data: encode(state, account: account), control: control)
            committed(state, revision: revision, account: account)
            return true
        }
        state = old
        state.noteRepairAttempt(device, at: now())
        try await save(state, revision: revision, account: account)
        return false
    }

    // The old session is archived, so delayed messages still decrypt.
    func rebuildSession(with device: EncryptionDevice, bundle: XMPPOMEMOBundle, state: inout AccountEncryptionState) throws -> EncryptionControl {
        let local = try engine(state, device.profile)
        let address = DeviceAddress(jid: device.jid, deviceID: device.deviceID)
        try local.trustIdentity(device.identityKey, for: address, resetSession: device.identityChanged)
        try local.establishSession(with: address, bundle: cryptoBundle(bundle))
        let control = try keyTransport(from: local, to: address, profile: device.profile)
        state.engines[device.profile.rawValue] = try local.snapshot()
        state.sessionWorks(device, sentAt: .distantFuture)
        state.noteRepairAttempt(device, at: now())
        return control
    }
}

extension EncryptionDevice {
    // One device is one attempt, whichever OMEMO version it wrote in.
    fileprivate var repairKey: String { "\(jid)|\(deviceID)" }
}

extension AccountEncryptionState {
    // Trusted, listed, and still the key last seen under its device ID.
    fileprivate func repairableDevice(_ id: String) -> EncryptionDevice? {
        guard let device = devices.first(where: { $0.id == id }), device.active, device.trust.permitsEncryption,
              devices.last(where: { $0.jid == device.jid && $0.profile == device.profile && $0.deviceID == device.deviceID })?.id == id else { return nil }
        return device
    }
}
