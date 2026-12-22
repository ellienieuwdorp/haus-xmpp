import MessageStore
import SwiftUI

// How many messages a search found, or that it is still running.
struct TimelineSearchStatus: ViewModifier {
    // Changes with each search that finishes; the count alone can stay the same.
    private struct Finished: Equatable {
        let listing: TimelineListing.ID
        let announcement: String?
    }

    private let finished: Finished

    init(_ presenter: ConversationPresenter) {
        finished = Finished(listing: presenter.listing.id, announcement: presenter.searchAnnouncement)
    }

    func body(content: Content) -> some View {
        content.onChange(of: finished) { _, finished in
            if finished.listing.isResults, let text = finished.announcement { AccessibilityNotification.Announcement(text).post() }
        }
    }
}

// The open chat's search and starred filter follow what the screen asks for.
struct TimelineSearch: ViewModifier {
    private struct Request: Equatable {
        let query: ChatSearchQuery
        let isLoaded: Bool
        let account: String
    }

    let model: AppModel
    let presenter: ConversationPresenter

    // Also once the chat has loaded: opening it, or coming back to it, ends the search that was running.
    func body(content: Content) -> some View {
        content
            .onChange(of: Request(query: .init(term: presenter.searchTerm, starredOnly: presenter.starredOnly),
                                  isLoaded: model.messagesLoadedFor == presenter.chatID, account: model.accountID), initial: true) { _, request in
                if request.isLoaded { model.filterTimeline(request.query, in: presenter.chatID) }
            }
            .modifier(TimelineSearchStatus(presenter))
    }
}
