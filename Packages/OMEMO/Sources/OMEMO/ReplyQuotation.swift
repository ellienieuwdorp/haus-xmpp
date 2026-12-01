import Foundation
import XMPPProtocol

/// The quotation an encrypted reply opens with: `> author`, each quoted line as `> line`, then a blank line. A reply
/// without an XEP-0461 reference (a group, a legacy OMEMO chat) carries it in the body alone.
public enum ReplyQuotation {
    public static func text(author: String, quoting body: String) -> String {
        let lines = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        return "> \(author)\n" + lines.map { "> \($0)\n" }.joined() + "\n"
    }

    /// `text` is the quotation exactly as `text(author:quoting:)` writes it, followed by `rest`.
    public static func split(_ text: String) -> (author: String, quote: String, rest: String)? {
        guard text.hasPrefix("> ") else { return nil }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)[...]
        guard let header = lines.popFirst() else { return nil }
        let author = String(header.dropFirst(2))
        guard MessageContent.validAddress(author) else { return nil }
        var quoted: [Substring] = []
        while let line = lines.first, line.hasPrefix("> ") {
            quoted.append(line.dropFirst(2))
            lines.removeFirst()
        }
        // Every quoted line starts with `> `, so the first blank line ends the quotation.
        guard !quoted.isEmpty, lines.popFirst() == "" else { return nil }
        return (author, quoted.joined(separator: "\n"), lines.joined(separator: "\n"))
    }

    /// A plain quote with no author, as Conversations writes one: leading lines that each open with `>` followed by a
    /// space, another `>` or nothing (so `>_<` is text), then the rest after any blank lines. `quote` loses one level.
    public static func splitPlain(_ text: String) -> (quote: String, rest: String)? {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)[...]
        var quoted: [Substring] = []
        while let line = lines.first, line.first == ">" {
            let inner = line.dropFirst()
            guard inner.isEmpty || inner.first == ">" || inner.first == " " else { break }
            quoted.append(inner.first == " " ? inner.dropFirst() : inner)
            lines.removeFirst()
        }
        while lines.first?.allSatisfy(\.isWhitespace) == true { lines.removeFirst() }
        guard !quoted.isEmpty, !lines.isEmpty else { return nil }
        return (quoted.joined(separator: "\n"), lines.joined(separator: "\n"))
    }

    /// `text` after the quotation it opens with, ours or a plain one; all of it when it opens with none or is only one.
    public static func reply(in text: String) -> String {
        if let rest = split(text)?.rest, !rest.isEmpty { return rest }
        return splitPlain(text)?.rest ?? text
    }
}
