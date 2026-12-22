import MessageStore

extension AppModel: TimelineFilterSource {
    func filterTimeline(_ query: ChatSearchQuery, in chatID: String) {
        timelineFilter.source = self
        timelineFilter.show(query, in: .init(account: accountID, chatID: chatID))
    }

    // A row the reader can act on: of the chat, or of what a search lists.
    func loadedMessage(_ id: String) -> ChatMessage? {
        messages.first { $0.id == id } ?? timelineFilter.results?.page.messages.first { $0.id == id }
    }

    func loadedReactions(to id: String) -> [AuthenticatedReaction] {
        messageReactions[id] ?? timelineFilter.results?.page.reactions[id] ?? []
    }

    func isReactableInGroup(_ id: String) -> Bool {
        reactableGroupMessages.contains(id) || timelineFilter.results?.page.reactableGroupMessages.contains(id) == true
    }

    func search(_ query: ChatSearchQuery, in scope: TimelineFilter.Scope) async throws -> ChatSearchHits {
        let hits = try await openStore(for: scope).searchChat(accountID: scope.account, chatID: scope.chatID, query)
        _ = try openStore(for: scope)
        return hits
    }

    func page(of hits: ArraySlice<ChatSearchHits.Hit>, in scope: TimelineFilter.Scope) async throws -> TimelinePage {
        let store = try openStore(for: scope)
        let stored = try await store.messages(accountID: scope.account, chatID: scope.chatID, hits: hits)
        let page = try await projectTimeline(stored, store: store, account: scope.account, chat: scope.chatID, endsWithNewest: false)
        _ = try openStore(for: scope)
        noteLinkPreviewHosts(of: page.messages)
        loadAttachments(page.messages, chat: scope.chatID)
        return page
    }

    func holdsWholeHistory(of scope: TimelineFilter.Scope) async throws -> Bool {
        let archive = isGroup(scope.chatID) ? scope.chatID : scope.account
        let holds = try await openStore(for: scope).holdsWholeArchive(accountID: scope.account, archiveID: archive)
        _ = try openStore(for: scope)
        return holds
    }

    // A store parked with no background time throws `suspended`; the front loads the chat, which searches again.
    func searchFailed(_ error: any Error) {
        if case MessageStoreError.suspended = error { return }
        self.error = "Could not search this chat."
    }

    private func openStore(for scope: TimelineFilter.Scope) throws -> MessageStore {
        guard accountID == scope.account, openChatID == scope.chatID, let store else { throw CancellationError() }
        return store
    }
}
