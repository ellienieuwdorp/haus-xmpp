enum ChatRoute: Hashable {
    case chat(String), details(String), encryption(String), groupDetails(String), media(String)

    // The chat whose own media page is on top of it.
    static func chatUnderMedia(in path: [ChatRoute]) -> String? {
        guard case .media(let chatID)? = path.last, path.dropLast().last == .chat(chatID) else { return nil }
        return chatID
    }
}
