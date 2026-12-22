import CoreGraphics
import Foundation
import MessageStore
import XMPPProtocol

typealias ChatMessage = StoredMessage

// Corners of what sits inset in a bubble or card, on the iPhone and the Mac. One in the outer shape's curve shares its
// centre, so the gap stays even round it; one beside a straight side, the footer, a caption or a quote has no curve
// to follow and keeps a slight rounding.
enum BubbleInsetCorners {
    static let besideStraightEdge: CGFloat = 4

    static func concentric(outerRadius: CGFloat, inset: CGFloat) -> CGFloat {
        max(besideStraightEdge, outerRadius - inset)
    }
}

// A photo or video fills its bubble edge to edge. It takes the bubble's own curve on each corner it reaches and is
// square where a quote above or a caption below meets it, so its shape is the part of the bubble it covers.
struct BubbleMediaCorners: Equatable {
    var topLeading: CGFloat = 0
    var topTrailing: CGFloat = 0
    var bottomLeading: CGFloat = 0
    var bottomTrailing: CGFloat = 0

    func covering(belowQuote: Bool, reachesBottom: Bool) -> BubbleMediaCorners {
        BubbleMediaCorners(topLeading: belowQuote ? 0 : topLeading, topTrailing: belowQuote ? 0 : topTrailing,
                           bottomLeading: reachesBottom ? bottomLeading : 0, bottomTrailing: reachesBottom ? bottomTrailing : 0)
    }
}

// White ink over a photo or video (the footer, a video's length, the play glyph) sits on a dark translucent backing,
// more opaque under Increase Contrast or Reduce Transparency. A captionless photo's footer keeps the bubble's usual
// insets, so it stays where a caption's footer would be.
enum MediaOverlay {
    static let scrimOpacity: CGFloat = 0.42
    static let strongScrimOpacity: CGFloat = 0.72
    static func opacity(strong: Bool) -> CGFloat { strong ? strongScrimOpacity : scrimOpacity }
    static let padding = CGSize(width: 6, height: 2.5)
    // From the bubble's bottom edge to the ink, on the iPhone and the Mac.
    static let bottomInset: CGFloat = 8
    static let playDiameter: CGFloat = 56
    // Clear of the length on the narrowest tile of an album.
    static let tilePlayScale: CGFloat = 0.6
    // The tallest a photo or video is shown, and the shortest, so one tall shot never fills the screen.
    static let tallest: CGFloat = 340
    static let shortest: CGFloat = 120

    static func height(width: CGFloat, aspectRatio: CGFloat) -> CGFloat {
        min(tallest, max(shortest, (width / aspectRatio).rounded()))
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
    var returned: ReturnedRevision? = nil
    var reply: TimelineReply? = nil
    var securityNotice: String? = nil
    var reactions: [TimelineReaction] = []
    var canReact: Bool = false
    var reactionUnavailableReason: String? = nil
    // The address a run and its colour follow.
    var author: String? = nil
    var authorName: String? = nil
    var contactName: String? = nil
    var isRetracted = false
    var isModerated = false
    var isEdited = false
    var canEdit = false
    var canUnsend = false
    var canReport = false
    var unreadable: UnreadableReason? = nil
    // Listed by search or the starred filter, out of its place in the chat.
    var isResult = false
    // Nil until it is sealed.
    var usesOlderEncryption: Bool?

    var authorLine: String? { author.map { authorName ?? ContactName.display(for: $0, title: nil) } }

    var showsPlaceholder: Bool { isRetracted || unreadable != nil }
    var placeholder: String {
        if let unreadable { return UnreadableCopy.bubble(unreadable, isOutgoing: isOutgoing) }
        return isOutgoing && !isModerated ? "You unsent a message" : Self.removal(isModerated: isModerated)
    }

    static func removal(isModerated: Bool) -> String { isModerated ? "Removed by a moderator" : "Message unsent" }

    var displayedText: String { showsPlaceholder ? placeholder : body }

    var links: [DetectedLink] { showsPlaceholder ? [] : LinkScan.links(in: body) }

    var footerText: String {
        [returned?.notice, isEdited ? "Edited" : nil, securityNotice, sentAt?.formatted(date: .omitted, time: .shortened)]
            .compactMap { $0 }.joined(separator: " · ")
    }
    var showsFooterText: Bool { sentAt != nil || returned != nil || securityNotice != nil || isEdited }
    var statusGlyph: MessageStatusGlyph? { isOutgoing ? status.map(MessageStatusGlyph.glyph(for:)) : nil }

    var accessibilityDescription: String { accessibilityDescription(sender: nil) }

    // `videoDuration` is the attached video's length once read from its file.
    func accessibilityDescription(sender: String?, videoDuration: TimeInterval? = nil) -> String {
        let shown = displayedText
        let speaker = isOutgoing ? "You" : (sender ?? authorLine ?? contactName ?? "Contact")
        var descriptions = [shown.isEmpty ? speaker : "\(speaker): \(shown)"]
        if unreadable != nil { descriptions.append("not readable on this device") }
        if isEdited { descriptions.append("edited") }
        if !showsPlaceholder, let attachment {
            let length = attachment.isVideo ? videoDuration.map { ", " + MediaDuration.spokenLabel($0) + "," } ?? "" : ""
            let download = attachment.localURL == nil ? ", " + attachment.downloadAccessibility : ""
            descriptions.append("\(attachment.kindLabel)\(length) \(attachment.name)\(download)")
        }
        if !showsPlaceholder, let linkPreview { descriptions.append(linkPreview.accessibilityDescription) }
        if let quote = reply { descriptions.append(quote.author.isEmpty ? "Quoting: \(quote.body)" : "Replying to \(quote.author): \(quote.body)") }
        if isStarred { descriptions.append("starred") }
        if let date = sentAt { descriptions.append(date.formatted(date: .abbreviated, time: .shortened)) }
        if isOutgoing, let state = status {
            descriptions.append(failure.flatMap { state == .failed ? "\(returned?.notice ?? "Not delivered"): \($0)" : nil } ?? state.accessibilityDescription)
        }
        if let notice = securityNotice { descriptions.append(notice) }
        if !reactions.isEmpty { descriptions.append(reactions.map(\.accessibilityDescription).joined(separator: ", ")) }
        return descriptions.joined(separator: ", ")
    }

    enum Status: String, Sendable, Equatable {
        case queued, submitting, unconfirmed, failed, serverAccepted, delivered, displayed

        var accessibilityDescription: String {
            switch self {
            case .queued: "Waiting to send"
            case .submitting: "Sending"
            case .unconfirmed: "Sending, not yet confirmed"
            case .failed: "Not sent"
            case .serverAccepted: "Sent"
            case .delivered: "Delivered"
            case .displayed: "Read"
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
        case .serverAccepted: .sent
        case .delivered: .delivered
        case .displayed: .read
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

// Neighbours decide the day header, run start (spacing, sender name) and run end (tail corner). A divider comes below the
// day header and above the bubble: over the first unread message, or over the first own one after the chat went back to
// older encryption.
struct TimelineRow: Equatable {
    let message: TimelineMessage
    let dateHeader: String?
    let startsRun: Bool
    let endsRun: Bool
    var showsUnreadDivider = false
    var startsOlderEncryption = false
    // Set on each photo and video of an album; its first one's row holds the others.
    var album: TimelineAlbum?
    var furtherTiles: [TimelineRow] = []
    // Follows an album and closes its bubble.
    var isCaption = false

    var divider: String? { showsUnreadDivider ? "Unread Messages" : startsOlderEncryption ? "Switched to Older Encryption" : nil }

    static func rows(for messages: [TimelineMessage], firstUnreadID: String? = nil) -> [TimelineRow] {
        let switched = olderEncryptionStarts(in: messages)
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
            starts.append(header != nil || !continues || message.id == firstUnreadID || switched.contains(message.id))
        }
        return messages.indices.map { index in
            TimelineRow(message: messages[index], dateHeader: headers[index], startsRun: starts[index],
                        endsRun: index == messages.count - 1 || starts[index + 1], showsUnreadDivider: messages[index].id == firstUnreadID,
                        startsOlderEncryption: switched.contains(messages[index].id))
        }
    }

    private static func olderEncryptionStarts(in messages: [TimelineMessage]) -> Set<String> {
        let own = messages.filter { $0.isOutgoing && !$0.isResult && $0.usesOlderEncryption != nil }
        return Set(zip(own, own.dropFirst()).filter { $0.usesOlderEncryption == false && $1.usesOlderEncryption == true }.map(\.1.id))
    }
}
