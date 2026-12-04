import Foundation

/// What a room says about itself: one bounded line each, never an address or invisible text. Nil when the room has not said
/// it on this connection, empty when it has none to show.
public struct XMPPRoomDetails: Sendable, Equatable {
    public var name: String?
    public var subject: String?
    public init(name: String? = nil, subject: String? = nil) { self.name = name; self.subject = subject }
}

extension XMPPRoomDetails {
    static let nameLimit = (characters: 80, bytes: 320), subjectLimit = (characters: 500, bytes: 2_000)

    // XEP-0045 §15.6: the room's disco identity. A name holding an address would pass for a contact.
    static func name(_ reply: XMLNode) -> String {
        let identities = reply.child("query", namespace: GroupChatWire.disco)?.children("identity", namespace: GroupChatWire.disco) ?? []
        let name = line(identities.first { $0.attributes["category"] == "conference" }?.attributes["name"] ?? "", nameLimit)
        // By scalar and in compatibility form, so neither a lookalike sign nor a mark on it hides an address.
        return name.precomposedStringWithCompatibilityMapping.contains(#/\S@\S/#.matchingSemantics(.unicodeScalar)) ? "" : name
    }

    // XEP-0045 §8.1: a message with a subject and no body changes the subject; with a body it is only a message's title.
    static func subject(_ node: XMLNode) -> String? {
        guard node.children("body", namespace: "jabber:client").isEmpty, node.children("thread", namespace: "jabber:client").isEmpty,
              let subject = node.children("subject", namespace: "jabber:client").first else { return nil }
        return line(subject.text, subjectLimit)
    }

    static func line(_ text: String, _ limit: (characters: Int, bytes: Int)) -> String {
        var marks = 0
        let scalars = (MessageContent.LinkMetadata.plainText(text) ?? "").unicodeScalars.filter { scalar in
            let category = scalar.properties.generalCategory
            // No script stacks more marks than this; a longer stack draws over other text.
            marks = [.nonspacingMark, .enclosingMark].contains(category) ? marks + 1 : 0
            // Emoji and some scripts need the joiners and tags; other format characters only hide.
            return marks <= 4 && (category != .format || [0x200C, 0x200D].contains(scalar.value) || (0xE0020...0xE007F).contains(scalar.value))
        }
        guard scalars.contains(where: { !$0.properties.isDefaultIgnorableCodePoint && !$0.properties.isWhitespace && $0 != "\u{2800}" }) else { return "" }
        var result = "", characters = 0, bytes = 0
        for character in String(String.UnicodeScalarView(scalars)) {
            guard characters < limit.characters, bytes + character.utf8.count <= limit.bytes else { return result.isEmpty ? "" : result + "…" }
            result.append(character)
            characters += 1
            bytes += character.utf8.count
        }
        return result
    }
}

extension XMPPClient {
    public func groupRoomDetails(_ room: String) -> XMPPRoomDetails { groupRooms[room]?.details ?? XMPPRoomDetails() }

    func noteRoomDetails(_ room: String, name: String? = nil, subject: String? = nil) throws {
        guard let known = groupRooms[room]?.details else { return }
        let details = XMPPRoomDetails(name: name ?? known.name, subject: subject ?? known.subject)
        guard details != known else { return }
        groupRooms[room]?.details = details
        try emit(.roomDetails(room: room, details))
    }
}
