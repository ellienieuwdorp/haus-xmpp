/// The loaded messages that replies quote, for what a quote shows of its original (a thumbnail, that it was unsent).
/// A reply sent from here names its original by local ID, a received one by the ID the original's sender gave it, which
/// resolves as in `MessageStore.reactionTarget`. Either way the original's author must be the one the reply names, so a
/// quote never shows what someone else sent. A reply may name them with the device they wrote from.
public struct QuotedMessages: Sendable {
    private var byID: [String: StoredMessage] = [:]
    private var byWireID: [String: [StoredMessage]] = [:]

    public init(named references: Set<String>, in messages: [StoredMessage]) {
        guard !references.isEmpty else { return }
        for message in messages {
            if references.contains(message.id) { byID[message.id] = message }
            if let wireID = message.wireID, references.contains(wireID) { byWireID[wireID, default: []].append(message) }
        }
    }

    public func original(of reply: MessageReply) -> StoredMessage? {
        let original = byID[reply.messageID] ?? sole(byWireID[reply.messageID] ?? [])
        guard let original, original.senderID == reply.senderID || reply.senderID.hasPrefix(original.senderID + "/") else { return nil }
        return original
    }

    private func sole(_ named: [StoredMessage]) -> StoredMessage? {
        let authenticated = named.filter(\.wireIDAuthenticated)
        let candidates = authenticated.isEmpty ? named : authenticated
        return candidates.count == 1 ? candidates.first : nil
    }
}
