import Foundation

struct MacTimelineContent: Equatable {
    var isLoaded = false
    var rows: [TimelineRow] = []
    var typing: TimelineTyping?
    var loadingEarlier = false
    var isGroup = false
    var holdsNewest = false
    var listing = TimelineListing()
}

enum MacTimelinePlace: Equatable {
    // The newest message, or the unread divider when more than a screen follows it.
    case opening
    case newest
    case row(id: String, top: CGFloat)
    case centered(String)

    var messageID: String? {
        switch self {
        case .row(let id, _), .centered(let id): id
        case .opening, .newest: nil
        }
    }
}

enum MacTimelineItem: Identifiable, Equatable {
    case loadingEarlier
    case message(TimelineRow)
    case typing(TimelineTyping)

    var id: String {
        switch self {
        case .loadingEarlier: TimelineItems.loadingEarlierID
        case .message(let row): row.message.id
        case .typing: TimelineItems.typingID
        }
    }
}
