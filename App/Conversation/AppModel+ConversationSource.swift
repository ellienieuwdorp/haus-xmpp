extension AppModel: ConversationSource {
    var timelineResults: TimelineFilter.Results? { timelineFilter.results }
    var isSearchSlow: Bool { timelineFilter.isSlow }
}
