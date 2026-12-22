import Foundation

/// The message payload grammar shared by plain stanzas and decrypted SCE `<content>`. `strict` decoding is for
/// authenticated content, where ambiguity about an identity, a target or a file is tampering and rejects the payload;
/// lenient decoding is for untrusted outer stanzas, where an ambiguous extension is dropped and the rest delivered.
public struct MessageContent: Sendable, Equatable {
    public struct Reply: Sendable, Equatable {
        /// Wire identity of the quoted message; nil emits only the visible quote.
        public let id: String?
        public let to: String
        /// The exact fallback text prefixed to the body. Empty sends the reference alone, as a file message must, whose
        /// body stays exactly its link.
        public let quote: String
        public init(id: String?, to: String, quote: String) { self.id = id; self.to = to; self.quote = quote }
    }
    public struct Reaction: Sendable, Equatable {
        public let targetID: String
        public let reactions: [String]
        public init(targetID: String, reactions: [String]) { self.targetID = targetID; self.reactions = reactions }
    }
    /// XEP-0184 `<received/>` or XEP-0333 `<displayed/>` about one of the peer's messages.
    public struct Receipt: Sendable, Equatable {
        public enum Kind: String, Sendable, Equatable { case delivered, displayed }
        public let targetID: String
        public let kind: Kind
        public init(targetID: String, kind: Kind) { self.targetID = targetID; self.kind = kind }
    }

    /// After the reply quote, if any.
    public var body: String
    public var reply: Reply?
    public var reaction: Reaction?
    /// The decoded set held values but no emoji: it changes nothing, where an empty set withdraws.
    public private(set) var ignoresReaction = false
    public var receipt: Receipt?
    /// `<request xmlns='urn:xmpp:receipts'/>` and `<markable xmlns='urn:xmpp:chat-markers:0'/>` on a message we send.
    public var requestsReceipt: Bool
    public var markable: Bool
    /// XEP-0424: wire identity of an own message to unsend. Carries no other content; the encoder emits the fallback
    /// body and the decoder drops it.
    public var retraction: String?
    /// XEP-0308: wire identity of the own message this body replaces.
    public var correction: String?
    public var originID: String?
    /// `body` is then its caption, which may be empty.
    public var fileSharing: FileSharing?
    /// XEP-0511 metadata about links in `body`, in body order. Read only from strict content of a text message; written
    /// only when valid for `body`. A file, reaction, receipt or retraction never carries it.
    public var linkMetadata: [LinkMetadata]

    public static let retractionFallback = "This person attempted to retract a previous message, but it's unsupported by your client."

    public init(body: String, reply: Reply? = nil, reaction: Reaction? = nil, receipt: Receipt? = nil, retraction: String? = nil, correction: String? = nil,
                requestsReceipt: Bool = false, markable: Bool = false, originID: String? = nil, fileSharing: FileSharing? = nil,
                linkMetadata: [LinkMetadata] = []) {
        self.body = body; self.reply = reply; self.reaction = reaction; self.receipt = receipt; self.linkMetadata = linkMetadata
        self.retraction = retraction; self.correction = correction
        self.requestsReceipt = requestsReceipt; self.markable = markable; self.originID = originID; self.fileSharing = fileSharing
    }

    /// The full `<body>`, quote included.
    public var text: String { (reply?.quote ?? "") + body }

    // What a client without XEP-0447 sees: the URL (legacy `aesgcm://` when encrypted) after the caption, declared as a
    // fallback so it can be stripped.
    private var fileFallback: String? {
        guard let fileSharing else { return nil }
        let link = fileSharing.aesgcmURL ?? fileSharing.url
        return body.isEmpty ? link : "\n" + link
    }

    public static let maximumDepth = 16
    public static let maximumReactionCount = 12

    /// All of `linkMetadata` when valid for this text message, else nothing.
    public var sendableLinkMetadata: [LinkMetadata] {
        guard fileSharing == nil, reaction == nil, receipt == nil, retraction == nil else { return [] }
        return LinkMetadata.validated(linkMetadata, body: body)
    }

    public func xml() throws -> String {
        guard Self.validXMLText(body), (!body.isEmpty || reaction != nil || receipt != nil || fileSharing != nil || retraction != nil),
              originID.map(Self.validIdentifier) ?? true,
              retraction.map(Self.validIdentifier) ?? true, correction.map(Self.validIdentifier) ?? true,
              retraction == nil || (body.isEmpty && reply == nil && reaction == nil && receipt == nil && correction == nil && fileSharing == nil),
              // A correction rewrites text: a body, or the caption of the file it re-sends.
              correction == nil || !body.isEmpty else { throw XMPPClientError.invalidConfiguration }
        var xml = ""
        if let retraction {
            xml += "<retract xmlns='urn:xmpp:message-retract:1' id='\(xmlEscaped(retraction))'/>"
            xml += "<fallback xmlns='urn:xmpp:fallback:0' for='urn:xmpp:message-retract:1'/>"
            xml += "<body xmlns='jabber:client'>\(xmlEscaped(Self.retractionFallback))</body>"
        }
        if let correction { xml += "<replace xmlns='urn:xmpp:message-correct:0' id='\(xmlEscaped(correction))'/>" }
        if let reply {
            // A reply with nothing visible must at least name its target.
            guard reply.id.map(Self.validIdentifier) ?? true, Self.validAddress(reply.to),
                  !reply.quote.isEmpty || reply.id != nil, Self.validXMLText(reply.quote) else { throw XMPPClientError.invalidConfiguration }
        }
        if !body.isEmpty || reply != nil || fileSharing != nil {
            xml += "<body xmlns='jabber:client'>\(xmlEscaped(text + (fileFallback ?? "")))</body>"
        }
        if let reply, let id = reply.id {
            xml += "<reply xmlns='urn:xmpp:reply:0' to='\(xmlEscaped(reply.to))' id='\(xmlEscaped(id))'/>"
            if !reply.quote.isEmpty {
                xml += "<fallback xmlns='urn:xmpp:fallback:0' for='urn:xmpp:reply:0'>"
                    + "<body start='0' end='\(reply.quote.unicodeScalars.count)'/></fallback>"
            }
        }
        xml += sendableLinkMetadata.map { $0.xml() }.joined()
        if let fileSharing, let fallback = fileFallback {
            xml += try fileSharing.xml()
            let start = text.unicodeScalars.count
            xml += "<fallback xmlns='urn:xmpp:fallback:0' for='\(FileSharing.namespace)'>"
                + "<body start='\(start)' end='\(start + fallback.unicodeScalars.count)'/></fallback>"
        }
        if let reaction {
            let values = try Self.normalizedReactions(reaction.reactions)
            guard Self.validIdentifier(reaction.targetID) else { throw XMPPClientError.invalidConfiguration }
            xml += "<reactions xmlns='urn:xmpp:reactions:0' id='\(xmlEscaped(reaction.targetID))'>"
            xml += values.map { "<reaction>\(xmlEscaped($0))</reaction>" }.joined() + "</reactions>"
        }
        if let receipt {
            guard Self.validIdentifier(receipt.targetID) else { throw XMPPClientError.invalidConfiguration }
            xml += receipt.kind == .delivered ? "<received xmlns='urn:xmpp:receipts' id='\(xmlEscaped(receipt.targetID))'/>"
                                             : "<displayed xmlns='urn:xmpp:chat-markers:0' id='\(xmlEscaped(receipt.targetID))'/>"
        }
        if requestsReceipt { xml += "<request xmlns='urn:xmpp:receipts'/>" }
        if markable { xml += "<markable xmlns='urn:xmpp:chat-markers:0'/>" }
        if let originID { xml += "<origin-id xmlns='urn:xmpp:sid:0' id='\(xmlEscaped(originID))'/>" }
        return xml
    }

    /// `node` is a `<message>` or an SCE `<content>`.
    public static func decode(_ node: XMLNode, strict: Bool) throws -> MessageContent {
        guard node.depth <= maximumDepth else { throw XMPPClientError.invalidConfiguration }
        func ambiguous() throws { if strict { throw XMPPClientError.invalidConfiguration } }

        let bodies = node.children("body", namespace: "jabber:client")
        if !bodies.allSatisfy(\.children.isEmpty) { try ambiguous() }
        var body = bodies.first { !$0.text.isEmpty }?.text ?? ""

        let origins = node.children("origin-id", namespace: "urn:xmpp:sid:0")
        var originID: String?
        // Multiple origin IDs are ambiguous; never pick one based on XML order.
        if origins.count > 1 { try ambiguous() }
        else if let origin = origins.first {
            if let id = origin.attributes["id"], validIdentifier(id), origin.children.isEmpty, origin.text.isEmpty { originID = id } else { try ambiguous() }
        }

        let reactionNodes = node.children("reactions", namespace: "urn:xmpp:reactions:0")
        var reaction = reactionNodes.count == 1 ? decodeReaction(reactionNodes[0]) : nil
        if reaction == nil, !reactionNodes.isEmpty { try ambiguous() }
        if reaction != nil, isReactionFallback(body, in: node) { body = "" }
        let ignoresReaction = reaction?.reactions.isEmpty == true && !reactionNodes[0].children.isEmpty
        if ignoresReaction { reaction = nil }

        var fileSharing: FileSharing?
        let files = node.children("file-sharing", namespace: FileSharing.namespace)
        if files.count > 1 { try ambiguous() }
        else if let file = files.first {
            if let decoded = FileSharing.decode(file) {
                fileSharing = decoded
                // Strip the URL appended for clients without XEP-0447.
                let ranges = node.children("fallback", namespace: "urn:xmpp:fallback:0").filter { $0.attributes["for"] == FileSharing.namespace }
                    .flatMap { $0.children("body", namespace: "urn:xmpp:fallback:0") }
                let scalars = Array(body.unicodeScalars)
                if ranges.count == 1, let start = ranges[0].attributes["start"].flatMap(Int.init), let end = ranges[0].attributes["end"].flatMap(Int.init),
                   start >= 0, start < end, end <= scalars.count {
                    body = String(String.UnicodeScalarView(scalars[..<start] + scalars[end...]))
                } else if ranges.isEmpty, body.trimmingCharacters(in: .whitespacesAndNewlines) == decoded.url {
                    body = ""
                }
            } else { try ambiguous() }
        }
        // A receipt names exactly one target; two receipts or a receipt of both kinds is ambiguous.
        var receipt: Receipt?
        let received = node.children("received", namespace: "urn:xmpp:receipts")
        let displayed = node.children("displayed", namespace: "urn:xmpp:chat-markers:0")
        if received.count + displayed.count > 1 { try ambiguous() }
        else if let marker = received.first ?? displayed.first {
            if let id = marker.attributes["id"], validIdentifier(id), marker.children.isEmpty, marker.text.isEmpty {
                receipt = Receipt(targetID: id, kind: received.isEmpty ? .displayed : .delivered)
            } else { try ambiguous() }
        }
        let requestsReceipt = !node.children("request", namespace: "urn:xmpp:receipts").isEmpty
        let markable = !node.children("markable", namespace: "urn:xmpp:chat-markers:0").isEmpty

        var reply = decodeReply(in: node, body: &body, hasFile: fileSharing != nil)
        // A retraction is the whole message: its fallback body is never shown, and other content beside it is a
        // contradiction.
        let retracts = node.children("retract", namespace: "urn:xmpp:message-retract:1")
        var retraction: String?
        if retracts.count > 1 { try ambiguous() }
        else if let retract = retracts.first {
            if let id = retract.attributes["id"], validIdentifier(id), retract.children.isEmpty { retraction = id } else { try ambiguous() }
        }
        // A reaction alone corrects no text.
        let replaces = reactionNodes.count == 1 && body.isEmpty ? [] : node.children("replace", namespace: "urn:xmpp:message-correct:0")
        var correction: String?
        if replaces.count > 1 { try ambiguous() }
        else if let replace = replaces.first {
            if let id = replace.attributes["id"], validIdentifier(id), replace.children.isEmpty, !body.isEmpty { correction = id } else { try ambiguous() }
        }
        if retraction != nil {
            if reaction != nil || ignoresReaction || correction != nil || receipt != nil || fileSharing != nil { try ambiguous() }
            body = ""; reply = nil; reaction = nil; correction = nil; receipt = nil
        }
        // Decorative: only authenticated text messages carry it, and a broken description drops the metadata, never the
        // message.
        let linkMetadata = strict && retraction == nil && reaction == nil && receipt == nil && fileSharing == nil
            ? LinkMetadata.decode(in: node, body: body) : []
        var content = MessageContent(body: body, reply: reply, reaction: reaction, receipt: receipt, retraction: retraction, correction: correction,
                                     requestsReceipt: requestsReceipt, markable: markable, originID: originID,
                                     fileSharing: retraction == nil ? fileSharing : nil, linkMetadata: linkMetadata)
        content.ignoresReaction = ignoresReaction
        return content
    }

    // A malformed fallback never discards message text: the body stays verbatim without a reply. A reference may also
    // come alone, but not with a body that opens with its own quotation, which then shows as the quote.
    private static func decodeReply(in node: XMLNode, body: inout String, hasFile: Bool) -> Reply? {
        let references = node.children("reply", namespace: "urn:xmpp:reply:0")
        let fallbacks = node.children("fallback", namespace: "urn:xmpp:fallback:0").filter { $0.attributes["for"] == "urn:xmpp:reply:0" }
        guard references.count == 1, let id = references[0].attributes["id"], validIdentifier(id),
              let author = references[0].attributes["to"].map({ JID.normalized($0) ?? $0 }), validAddress(author) else { return nil }
        guard let fallback = fallbacks.first else { return body.hasPrefix(">") ? nil : Reply(id: id, to: author, quote: "") }
        let ranges = fallback.children("body", namespace: "urn:xmpp:fallback:0"), scalars = Array(body.unicodeScalars)
        guard fallbacks.count == 1, ranges.count == 1, ranges[0].attributes["start"] == "0", let end = ranges[0].attributes["end"].flatMap(Int.init),
              end > 0, end < scalars.count || (hasFile && end == scalars.count) else { return nil }
        let quote = String(String.UnicodeScalarView(scalars[..<end]))
        guard quote.utf8.count <= 16_384 else { return nil }
        body = String(String.UnicodeScalarView(scalars[end...]))
        return Reply(id: id, to: author, quote: quote)
    }

    // XEP-0444 sends the complete set; an empty set withdraws. Duplicate, non-emoji and surplus values are ignored, as the
    // XEP permits, so a foreign client cannot poison a ratchet.
    private static func decodeReaction(_ container: XMLNode) -> Reaction? {
        guard let target = container.attributes["id"], validIdentifier(target),
              container.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              container.children.allSatisfy({ child in
                  child.name == "reaction" && child.namespace == "urn:xmpp:reactions:0" && child.children.isEmpty && validXMLText(child.text)
              }) else { return nil }
        var seen: Set<String> = []
        let values = container.children.map { canonicalEmoji($0.text) }.filter { isEmoji($0) && seen.insert($0).inserted }
        return Reaction(targetID: target, reactions: values.prefix(maximumReactionCount).sorted())
    }

    // XEP-0428: the body only tells clients without XEP-0444 about the reaction, after a reply quotation or not.
    private static func isReactionFallback(_ body: String, in node: XMLNode) -> Bool {
        let namespace = "urn:xmpp:fallback:0", reactions = "urn:xmpp:reactions:0"
        let fallbacks = node.children("fallback", namespace: namespace).filter { [reactions, "urn:xmpp:reply:0"].contains($0.attributes["for"]) }
        guard fallbacks.contains(where: { $0.attributes["for"] == reactions }) else { return false }
        let scalars = Array(body.unicodeScalars)
        var covered = IndexSet()
        for fallback in fallbacks {
            if fallback.children.isEmpty { return true }
            for range in fallback.children("body", namespace: namespace) {
                guard let start = Int(range.attributes["start"] ?? "0"), let end = Int(range.attributes["end"] ?? "\(scalars.count)"),
                      start >= 0, start < end, end <= scalars.count else { continue }
                covered.insert(integersIn: start..<end)
            }
        }
        return scalars.indices.allSatisfy { covered.contains($0) || scalars[$0].properties.isWhitespace }
    }

    /// Deduplicated and sorted, so equal intentions produce equal bytes. Keeps each spelling, so a queued set still renders
    /// the stanza already saved for it.
    public static func normalizedReactions(_ values: [String]) throws -> [String] {
        guard values.count <= maximumReactionCount, values.allSatisfy(isEmoji) else { throw XMPPClientError.invalidConfiguration }
        return Array(Set(values)).sorted()
    }

    /// For comparing and showing a set, whichever client spelled it.
    public static func canonicalReactions(_ values: [String]) -> [String] { Set(values.map(canonicalEmoji)).sorted() }

    /// Clients differ in the variation selectors they send. This is Unicode's fully-qualified spelling, the one the
    /// emoji picker offers: U+FE0F after every character that would otherwise be drawn as text, and nowhere else.
    public static func canonicalEmoji(_ value: String) -> String {
        let scalars = value.unicodeScalars.filter { $0 != "\u{FE0E}" && $0 != "\u{FE0F}" }
        var result = String.UnicodeScalarView()
        for (index, scalar) in zip(scalars.indices, scalars) {
            result.append(scalar)
            let next = scalars[scalars.index(after: index)...].first
            guard scalar.properties.isEmoji, !scalar.properties.isEmojiPresentation, next?.properties.isEmojiModifier != true,
                  !scalar.isASCII || next == "\u{20E3}" else { continue }
            result.append("\u{FE0F}")
        }
        return String(result)
    }

    public static func isEmoji(_ value: String) -> Bool {
        guard value.count == 1, value.utf8.count <= 64 else { return false }
        let scalars = value.unicodeScalars
        // Unicode's emoji property includes bare ASCII digits, which need a keycap sequence; text-presentation emoji
        // need VS16.
        return scalars.contains { $0.properties.isEmojiPresentation }
            || (scalars.contains { $0.properties.isEmoji } && scalars.contains { $0.value == 0xfe0f || $0.value == 0x20e3 })
    }

    /// Rejects identifiers that attribute normalization would change.
    public static func validIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 1_024 && !value.contains(where: { $0.isWhitespace }) && validXMLText(value)
    }
    public static func validAddress(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 3_071 && !value.contains(where: { $0.isWhitespace }) && validXMLText(value)
    }
    public static func validXMLText(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy {
            $0.value == 9 || $0.value == 10 || $0.value == 13 ||
            (0x20...0xD7FF).contains($0.value) || (0xE000...0xFFFD).contains($0.value) ||
            (0x10000...0x10FFFF).contains($0.value)
        }
    }
}
