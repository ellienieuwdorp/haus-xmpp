#if DEBUG
// The inspector pages that `-haus-inspector-page` and the tour's `inspector-page` step name; any other name is details.
extension ChatRoute {
    static func inspectorPage(_ page: String, chatID: String, isGroup: Bool) -> [ChatRoute] {
        switch page {
        case "encryption": [isGroup ? .groupDetails(chatID) : .encryption(chatID)]
        case "media": [.media(chatID)]
        default: []
        }
    }
}
#endif
