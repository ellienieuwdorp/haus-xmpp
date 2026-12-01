import Foundation
import MessageStore
import XMPPProtocol

extension OMEMOService {
    // With no other own device to read them, queued notes to self stay here unsealed: the sending device is never a
    // recipient. Undecided own devices or a failed refresh leave them queued for the pass to hold and report.
    func keepingNotesOnThisDevice(account: String, transport: any OMEMOTransport) async throws -> (queued: [StoredMessage], kept: Set<String>) {
        let queued = try await store.queuedOutgoing(accountID: account)
        guard queued.contains(where: { $0.chatID == account }) else { return (queued, []) }
        var kept = Set<String>()
        do {
            try await refreshUnlessCurrent(account: account, peer: account, profile: nil, transport: transport, updateSelection: true)
            let (_, state) = try await load(account)
            let profile = state.profiles[account]
            let own = try ownDevices(state, account: account).filter { $0.active && (profile == nil || $0.profile == profile) }
            guard !own.contains(where: { $0.trust == .undecided || $0.trust.permitsEncryption }) else { return (queued, []) }
            for note in queued where note.chatID == account {
                guard try await store.encryptedOutgoing(accountID: account, messageID: note.id) == nil else { continue }
                try await store.keepQueuedNoteOnThisDevice(accountID: account, messageID: note.id)
                kept.insert(note.id)
            }
        } catch {
            if error is CancellationError { throw error }
        }
        return (queued.filter { !kept.contains($0.id) }, kept)
    }
}
