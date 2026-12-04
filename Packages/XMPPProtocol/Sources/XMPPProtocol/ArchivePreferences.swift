import Foundation

/// XEP-0441 archiving preferences: what the server keeps of the account's messages.
public struct XMPPArchivePreferences: Sendable, Equatable {
    public enum Default: String, Sendable {
        case always, never
        /// Only messages with contacts.
        case roster
    }

    /// For everyone in neither list.
    public var standard: Default
    /// As the server spells them.
    public let always: [String]
    public let never: [String]

    public init(standard: Default, always: [String] = [], never: [String] = []) {
        self.standard = standard; self.always = always; self.never = never
    }
}

extension XMPPArchivePreferences {
    static let request = "<prefs xmlns='\(ArchiveQuery.namespace)'/>"

    // A set replaces both lists, so anything here that could not be written back refuses the whole answer.
    init(result: XMLNode) throws {
        let prefs = try OMEMOWire.singleton(result, "prefs", ArchiveQuery.namespace)
        guard let standard = prefs.attributes["default"].flatMap(Default.init), prefs.children.count <= 2 else {
            throw XMPPIQError.malformedResponse
        }
        func list(_ name: String) throws -> [String] {
            let lists = prefs.children(name, namespace: ArchiveQuery.namespace)
            guard lists.count <= 1 else { throw XMPPIQError.malformedResponse }
            return try (lists.first?.children ?? []).map { entry in
                guard entry.name == "jid", entry.namespace == ArchiveQuery.namespace, !entry.text.isEmpty else { throw XMPPIQError.malformedResponse }
                return entry.text
            }
        }
        self.init(standard: standard, always: try list("always"), never: try list("never"))
        guard prefs.children.allSatisfy({ ["always", "never"].contains($0.name) }) else { throw XMPPIQError.malformedResponse }
    }

    var xml: String {
        func list(_ name: String, _ entries: [String]) -> String {
            "<\(name)>" + entries.map { "<jid>\(xmlEscaped($0))</jid>" }.joined() + "</\(name)>"
        }
        return "<prefs xmlns='\(ArchiveQuery.namespace)' default='\(standard.rawValue)'>\(list("always", always))\(list("never", never))</prefs>"
    }
}

extension XMPPClient {
    public func archivePreferences() async throws -> XMPPArchivePreferences {
        try XMPPArchivePreferences(result: await requestIQ(type: "get", to: nil, payload: XMPPArchivePreferences.request))
    }

    /// Changes only the default: the lists go back as just read. Returns what the server applied, which its policy may
    /// make something else.
    public func setArchiveDefault(_ standard: XMPPArchivePreferences.Default) async throws -> XMPPArchivePreferences {
        var preferences = try await archivePreferences()
        preferences.standard = standard
        return try XMPPArchivePreferences(result: await requestIQ(type: "set", to: nil, payload: preferences.xml))
    }
}
