import Foundation

// Messages written on a stream without XEP-0198. The server processes a client's stanzas in order (RFC 6120 §10.1), so a
// ping's result proves that it accepted every message written before that ping.
struct UncountedMessages {
    private var ids: [String] = []
    private var settledCount = 0
    private var writtenBefore: [String: Int] = [:]

    var isEmpty: Bool { ids.isEmpty }

    // Past the limit a message stays unconfirmed, for the archive to settle.
    mutating func record(_ xml: String) {
        guard ids.count < StreamManagement.maxReplayableEntries, xml.hasPrefix("<message"), let node = try? StreamManagement.stanza(xml),
              !StreamManagement.isHintOnly(node), let id = node.attributes["id"] else { return }
        ids.append(id)
    }

    mutating func ping() -> String? {
        guard !ids.isEmpty else { return nil }
        let id = UUID().uuidString
        writtenBefore[id] = settledCount + ids.count
        return id
    }

    mutating func settle(_ ping: String) -> [String]? {
        guard let written = writtenBefore.removeValue(forKey: ping) else { return nil }
        let answered = Array(ids.prefix(max(0, written - settledCount)))
        ids.removeFirst(answered.count)
        settledCount += answered.count
        return answered
    }
}

extension StreamManagement {
    func acceptancePing() -> String? { uncounted.ping() }

    // False when `ping` is not one of ours.
    func settle(ping: String, accepted: Bool) async throws -> Bool {
        await gate.enter()
        do {
            let messages = uncounted.settle(ping)
            if accepted, let messages, !messages.isEmpty, let snapshot { try await commit(snapshot, acknowledged: messages) }
            await gate.leave()
            return messages != nil
        } catch { await gate.leave(); throw error }
    }
}

extension XMPPClient {
    /// An XEP-0198 `<r/>`, or a ping on a stream without it; the answer arrives as `streamAcknowledged`.
    public func requestAcknowledgement() async throws {
        guard phase == .online, let streamManagement else { throw XMPPClientError.notConnected }
        if smOffered { return try await write("<r xmlns='urn:xmpp:sm:3'/>") }
        guard let ping = await streamManagement.acceptancePing() else { return }
        try await write("<iq type='get' id='\(ping)'><ping xmlns='urn:xmpp:ping'/></iq>")
    }

    // Ends the saved session: resuming it later could repeat messages sent again meanwhile.
    func becomeOnlineUncounted(token: UUID) async throws {
        smOffered = false
        try await streamManagement?.enable(accountID: username + "@" + domain, fullJID: boundJID, streamID: nil, counted: false)
        try await becomeOnline(token: token)
    }

    // In the reader, like an `<a/>`, so a disconnect that joins the reader also joins this commit.
    func settleAcceptancePing(_ node: XMLNode) async throws {
        guard !smOffered, let id = node.attributes["id"], let account = OMEMOWire.bareJID(boundJID), let streamManagement,
              IQReplyScope(recipient: nil, accountBareJID: account, accountFullJID: boundJID, serverDomain: domain).accepts(node),
              try await streamManagement.settle(ping: id, accepted: node.attributes["type"] == "result") else { return }
        try emit(.streamAcknowledged)
    }
}
