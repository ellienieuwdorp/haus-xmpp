import MessageStore
import XMPPProtocol

extension OMEMOService {
    func recipientsChanged(since saved: PreparedEnvelope, peer: String, account: String) async throws -> Bool {
        let state = try await load(account).1, version = state.profiles[peer] ?? saved.envelope.profile
        let current = try state.directRecipients(account: account, peer: peer, version)
        return version != saved.envelope.profile || current.map(\.id).sorted() != saved.recipientIdentities.sorted()
    }

    // Ciphertext that may have been written keeps its recipients: a device trusted since misses this one message, and one no
    // longer trusted or listed blocks it.
    func validatePrepared(_ saved: PreparedEnvelope, state: AccountEncryptionState, account: String) throws {
        let owners = Set(saved.recipientIdentities.compactMap { id in state.devices.first { $0.id == id }?.jid }).union([account])
        let current = state.devices.filter { owners.contains($0.jid) && $0.profile == saved.envelope.profile && $0.active }
        guard !current.contains(where: { $0.trust == .undecided }), try saved.envelope.senderDeviceID == localDeviceID(state, saved.envelope.profile),
              Set(saved.recipientIdentities).isSubset(of: current.filter { $0.trust.permitsEncryption }.map(\.id)) else { throw OMEMOError.recipientSetChanged }
        for id in saved.recipientIdentities {
            guard let device = state.devices.first(where: { $0.id == id }), device.active,
                  device.trust.permitsEncryption else { throw OMEMOError.trustRequired }
        }
    }
}

extension OMEMOError {
    var refusesReplay: Bool {
        [.trustRequired, .versionChoiceRequired, .recipientSetChanged, .unsupportedEncryptedReactions, .unsupportedMessageUpdate].contains(self)
    }
}
