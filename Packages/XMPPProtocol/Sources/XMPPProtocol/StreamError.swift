import Foundation
import os

/// The server's reason for ending the stream (RFC 6120 §4.9). The host in a `see-other-host` is never read: following it
/// would let the server choose whom the client signs in to.
public struct XMPPStreamError: Error, Sendable, Equatable {
    /// RFC 6120 §4.9.3. A condition this client does not know reads as `undefinedCondition`.
    public enum Condition: String, Sendable {
        case badFormat = "bad-format"
        case badNamespacePrefix = "bad-namespace-prefix"
        case conflict
        case connectionTimeout = "connection-timeout"
        case hostGone = "host-gone"
        case hostUnknown = "host-unknown"
        case improperAddressing = "improper-addressing"
        case internalServerError = "internal-server-error"
        case invalidFrom = "invalid-from"
        case invalidNamespace = "invalid-namespace"
        case invalidXML = "invalid-xml"
        case notAuthorized = "not-authorized"
        case notWellFormed = "not-well-formed"
        case policyViolation = "policy-violation"
        case remoteConnectionFailed = "remote-connection-failed"
        case reset
        case resourceConstraint = "resource-constraint"
        case restrictedXML = "restricted-xml"
        case seeOtherHost = "see-other-host"
        case systemShutdown = "system-shutdown"
        case undefinedCondition = "undefined-condition"
        case unsupportedEncoding = "unsupported-encoding"
        case unsupportedFeature = "unsupported-feature"
        case unsupportedStanzaType = "unsupported-stanza-type"
        case unsupportedVersion = "unsupported-version"
    }

    public let condition: Condition
    /// The server's own words, for logs only.
    public let text: String?

    public init(_ condition: Condition, text: String? = nil) { self.condition = condition; self.text = text }

    init?(_ node: XMLNode) {
        guard node.name == "error", node.namespace == "http://etherx.jabber.org/streams" else { return nil }
        let namespace = "urn:ietf:params:xml:ns:xmpp-streams"
        let name = node.children.first { $0.namespace == namespace && $0.name != "text" }?.name
        let text = node.child("text", namespace: namespace)?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.init(name.flatMap(Condition.init) ?? .undefinedCondition, text: text.isEmpty ? nil : String(text.prefix(200)))
    }

    /// One line for the person using the app.
    public var summary: String {
        switch condition {
        case .conflict: "Another device took over this connection"
        case .hostGone, .hostUnknown: "Server does not serve this domain"
        case .policyViolation: "Server refused the connection"
        case .resourceConstraint: "Server is too busy"
        case .systemShutdown: "Server is shutting down"
        default: "Server ended the connection"
        }
    }

    func logged() -> Self {
        Logger(subsystem: "haus.xmpp.ios", category: "xmpp")
            .error("Stream error \(condition.rawValue, privacy: .public): \(text ?? "", privacy: .private)")
        return self
    }

    // False where the server would have told a stream that sent nothing ahead the same, so dialling again at once in the
    // plain order is no answer to it.
    var mayBlameEarlyData: Bool {
        switch condition {
        case .conflict, .connectionTimeout, .hostGone, .hostUnknown, .resourceConstraint, .seeOtherHost, .systemShutdown: false
        default: true
        }
    }
}
