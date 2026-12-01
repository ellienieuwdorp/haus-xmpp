import CoreGraphics
import Foundation
import MessageStore
import XMPPProtocol

typealias ChatMessage = StoredMessage

// Corners of what sits inset in a bubble or card, on the iPhone and the Mac. One in the outer shape's curve shares its
// centre, so the gap stays even round it; one beside a straight side, the footer, a caption or a quote has no curve
// to follow and keeps a slight rounding.
enum BubbleInsetCorners {
    // The bubble-coloured frame around a photo or video.
    static let mediaFrame: CGFloat = 3
    static let besideStraightEdge: CGFloat = 4

    static func concentric(outerRadius: CGFloat, inset: CGFloat) -> CGFloat {
        max(besideStraightEdge, outerRadius - inset)
    }

    // The footer or a caption always follows a photo or video; a quote above it takes the bubble's top curves.
    static func media(bubbleRadius: CGFloat, belowQuote: Bool) -> (top: CGFloat, bottom: CGFloat) {
        (belowQuote ? besideStraightEdge : concentric(outerRadius: bubbleRadius, inset: mediaFrame), besideStraightEdge)
    }
}

struct TimelineReply: Sendable, Equatable {
    let author: String
    let body: String
    var thumbnail: TimelineAttachment? = nil
    // Local ID for a reply sent from here, the ID its sender saw for a received one; the store resolves either.
    var messageID: String? = nil
    static let thumbnailSide: CGFloat = 36
}

struct TimelineReaction: Sendable, Equatable {
    let emoji: String
    let count: Int
    let isSelected: Bool

    // The quick set the user configured; reaction pills keep the default order so they never reorder under a change.
    static var choices: [String] { ReactionEmojiMemory.quickReactions() }
    static func name(for emoji: String) -> String {
        switch emoji {
        case "❤️": "heart"
        case "👍": "thumbs up"
        case "😂": "tears of joy"
        case "😮": "surprised"
        case "😢": "sad"
        case "🙏": "folded hands"
        default: EmojiCatalog.name(of: emoji) ?? emoji
        }
    }
    var accessibilityDescription: String {
        "\(count) \(Self.name(for: emoji)) \(count == 1 ? "reaction" : "reactions")" + (isSelected ? ", including you" : "")
    }
}

struct TimelineAttachment: Sendable, Equatable {
    let name: String
    let mediaType: String
    let size: Int
    let width: Int?
    let height: Int?
    // Plaintext on disk once sent, or downloaded and verified.
    var localURL: URL? = nil
    var download: AttachmentDownloadState = .loading
    var isImage: Bool { mediaType.hasPrefix("image/") }
    var isVideo: Bool { mediaType.hasPrefix("video/") }
    var showsPreview: Bool { isImage || isVideo }
    var aspectRatio: CGFloat {
        guard let width, let height, width > 0, height > 0 else { return 4 / 3 }
        return CGFloat(width) / CGFloat(height)
    }
    var kindLabel: String { isImage ? "Photo" : isVideo ? "Video" : "File" }
    var downloadDetail: String {
        let size = self.size > 0 ? ByteCountFormatter.string(fromByteCount: Int64(self.size), countStyle: .file) : nil
        let parts: [String?] = switch download {
        case .loading: [size, "Downloading…"]
        case .tapToDownload: [size, "Tap to download"]
        // Short enough for the file card's one detail line.
        case .failed: ["Failed", "Tap to retry"]
        case .mismatch: ["Doesn’t match its message"]
        case .tooLarge: [size, "Too large to download"]
        }
        return parts.compactMap { $0 }.joined(separator: " · ")
    }
    var downloadAccessibility: String {
        switch download {
        case .loading: "downloading"
        case .tapToDownload: "not downloaded"
        case .failed: "could not be downloaded"
        case .mismatch: "does not match its message, not downloaded"
        case .tooLarge: "too large to download"
        }
    }
}

struct TimelineMessage: Identifiable, Sendable, Equatable {
    let id: String
    let body: String
    let isOutgoing: Bool
    let isStarred: Bool
    var attachment: TimelineAttachment? = nil
    var linkPreview: TimelineLinkPreview? = nil
    var wantsLinkPreview = false
    var sentAt: Date? = nil
    var status: Status? = nil
    var failure: String? = nil
    var reply: TimelineReply? = nil
    var securityNotice: String? = nil
    var reactions: [TimelineReaction] = []
    var canReact: Bool = false
    var reactionUnavailableReason: String? = nil
    var author: String? = nil
    var isRetracted = false
    var isEdited = false
    var canEdit = false
    var canUnsend = false
    var canReport = false
    var unreadable: UnreadableReason? = nil

    var showsPlaceholder: Bool { isRetracted || unreadable != nil }
    var placeholder: String {
        if let unreadable { return UnreadableCopy.bubble(unreadable, isOutgoing: isOutgoing) }
        return isOutgoing ? "You unsent a message" : "Message unsent"
    }

    var displayedText: String { showsPlaceholder ? placeholder : body }

    var links: [DetectedLink] { showsPlaceholder ? [] : LinkScan.links(in: body) }

    var footerText: String {
        [isEdited ? "Edited" : nil, securityNotice, sentAt?.formatted(date: .omitted, time: .shortened)].compactMap { $0 }.joined(separator: " · ")
    }
    var showsFooterText: Bool { sentAt != nil || securityNotice != nil || isEdited }
    var statusGlyph: MessageStatusGlyph? { isOutgoing ? status.map(MessageStatusGlyph.glyph(for:)) : nil }

    var accessibilityDescription: String { accessibilityDescription(sender: nil) }

    func accessibilityDescription(sender: String?) -> String {
        let shown = displayedText
        let speaker = isOutgoing ? "You" : (sender ?? author ?? "Contact")
        var descriptions = [shown.isEmpty ? speaker : "\(speaker): \(shown)"]
        if unreadable != nil { descriptions.append("not readable on this device") }
        if isEdited { descriptions.append("edited") }
        if !showsPlaceholder, let attachment { descriptions.append("\(attachment.kindLabel) \(attachment.name)" + (attachment.localURL == nil ? ", " + attachment.downloadAccessibility : "")) }
        if !showsPlaceholder, let linkPreview { descriptions.append(linkPreview.accessibilityDescription) }
        if let quote = reply { descriptions.append(quote.author.isEmpty ? "Quoting: \(quote.body)" : "Replying to \(quote.author): \(quote.body)") }
        if isStarred { descriptions.append("starred") }
        if let date = sentAt { descriptions.append(date.formatted(date: .abbreviated, time: .shortened)) }
        if isOutgoing, let state = status {
            descriptions.append(failure.flatMap { state == .failed ? "Not delivered: \($0)" : nil } ?? state.accessibilityDescription)
        }
        if let notice = securityNotice { descriptions.append(notice) }
        if !reactions.isEmpty { descriptions.append(reactions.map(\.accessibilityDescription).joined(separator: ", ")) }
        return descriptions.joined(separator: ", ")
    }

    // `saved` and `keptOnThisDevice` are Note to Self only: the server holds the note, or no other own device could
    // read it and it was never sent.
    enum Status: String, Sendable, Equatable {
        case queued, submitting, unconfirmed, failed, serverAccepted, delivered, displayed, saved, keptOnThisDevice

        var accessibilityDescription: String {
            switch self {
            case .queued: "Waiting to send"
            case .submitting: "Sending"
            case .unconfirmed: "Sending, not yet confirmed"
            case .failed: "Not sent"
            case .serverAccepted: "Sent"
            case .delivered: "Delivered"
            case .displayed: "Read"
            case .saved: "Saved"
            case .keptOnThisDevice: NoteToSelf.keptStatus
            }
        }

        var canRetry: Bool { self == .unconfirmed || self == .failed }
    }
}

// A socket write is not delivery: until the server accepts the message it keeps the dashed ring, spinning only while
// the outbox works on it.
enum MessageStatusGlyph: Equatable, Sendable {
    case sending(spinning: Bool), sent, delivered, read, failed

    static func glyph(for status: TimelineMessage.Status) -> MessageStatusGlyph {
        switch status {
        case .queued, .submitting: .sending(spinning: true)
        case .unconfirmed: .sending(spinning: false)
        case .failed: .failed
        case .serverAccepted, .keptOnThisDevice: .sent
        case .delivered: .delivered
        case .displayed, .saved: .read
        }
    }
}

struct TimelineTyping: Sendable, Equatable {
    let author: String?
    let colorKey: String
    let accessibilityLabel: String
}

// The band a quote's jump lights behind the message it lands on: the row's full width, and the message (author line,
// bubble and reaction pills) with `padding` above and below. The padding is the 2 pt gap between two messages of a
// run, so the band meets a neighbour's bubble without covering it, and a day header stays outside.
enum TimelineHighlight {
    static let padding: CGFloat = 2

    static func band(around message: CGRect, rowWidth: CGFloat) -> CGRect {
        CGRect(x: 0, y: message.minY - padding, width: max(0, rowWidth), height: message.height + 2 * padding)
    }
}

// Neighbours decide the day header, run start (spacing, sender name) and run end (tail corner).
struct TimelineRow: Equatable {
    let message: TimelineMessage
    let dateHeader: String?
    let startsRun: Bool
    let endsRun: Bool

    static func rows(for messages: [TimelineMessage]) -> [TimelineRow] {
        let calendar = Calendar.current
        var headers: [String?] = []
        var starts: [Bool] = []
        var lastDay: Date?
        for (index, message) in messages.enumerated() {
            var header: String?
            if let date = message.sentAt {
                if lastDay.map({ !calendar.isDate($0, inSameDayAs: date) }) ?? true {
                    header = calendar.isDateInToday(date) ? "Today" : calendar.isDateInYesterday(date) ? "Yesterday" : date.formatted(date: .abbreviated, time: .omitted)
                }
                lastDay = date
            }
            let previous = index > 0 ? messages[index - 1] : nil
            let continues = previous.map { $0.isOutgoing == message.isOutgoing && $0.author == message.author } ?? false
            headers.append(header)
            starts.append(header != nil || !continues)
        }
        return messages.indices.map { index in
            TimelineRow(message: messages[index], dateHeader: headers[index], startsRun: starts[index],
                        endsRun: index == messages.count - 1 || starts[index + 1])
        }
    }
}
