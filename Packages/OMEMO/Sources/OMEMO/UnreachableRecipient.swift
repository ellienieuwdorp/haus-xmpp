import Foundation
import MessageStore
import XMPPProtocol

// The recipient's server, or ours for it, answered that the address takes no stanzas. `item-not-found` is none of these:
// the account exists and publishes no devices, so its messages wait for some.
struct UnreachableRecipient: Error {
    static let conditions: Set<String> = ["service-unavailable", "gone", "jid-malformed", "remote-server-not-found"]
    let condition: String
}

func asStanzaError<T>(_ refresh: () async throws -> T) async throws -> T {
    do { return try await refresh() } catch let refusal as UnreachableRecipient { throw XMPPIQError.stanza(condition: refusal.condition) }
}

extension DeviceLookups {
    func requireReachable(_ peer: String, account: String) throws {
        guard peer != account else { return }
        var refusal: String?
        for profile in XMPPOMEMOProfile.allCases {
            do { _ = try list(peer, profile); return }
            catch XMPPIQError.stanza(let condition) where UnreachableRecipient.conditions.contains(condition) { refusal = refusal ?? condition }
            catch { return }
        }
        if let refusal { throw UnreachableRecipient(condition: refusal) }
    }
}

extension OMEMOService {
    func fail(_ queued: [StoredMessage], to chat: String, _ refusal: UnreachableRecipient) async throws -> [RejectedOutgoing] {
        var failed: [RejectedOutgoing] = []
        for message in queued where message.chatID == chat {
            guard try await store.failQueuedOutgoing(accountID: message.accountID, messageID: message.id, rejection: refusal.condition) else { continue }
            failed.append(RejectedOutgoing(chatID: chat, messageID: message.id, rejection: refusal.condition))
        }
        return failed
    }

    /// Takes no operation gate: nothing is decrypted and no crypto state changes.
    public func rejectOutgoing(account: String, error: XMPPMessageError, firstOnly: Bool = false, now: Date = Date()) async throws -> RejectedOutgoing? {
        // An error one of a peer's resources wrote names a full JID; the message may still have reached the others.
        guard let chat = error.bouncedAddress else { return nil }
        return try await store.rejectOutgoing(accountID: account, chatID: chat, wireID: error.id, rejection: error.rejection, firstOnly: firstOnly,
                                              temporary: error.isTemporary, now: now)
    }
}
