enum ChatRoute: Hashable {
    case chat(String), details(String), encryption(String), groupDetails(String), media(String)

    var chatID: String {
        switch self {
        case .chat(let chatID), .details(let chatID), .encryption(let chatID), .groupDetails(let chatID), .media(let chatID): chatID
        }
    }

    private var isChat: Bool { if case .chat = self { true } else { false } }

    // The chat whose own pages (its details and the pages they lead to) are on top of it.
    static func chatUnderPages(in path: [ChatRoute]) -> String? {
        guard let top = topChat(in: path), top.index < path.count - 1 else { return nil }
        return top.chatID
    }

    // A chat is pushed. A chat's page opens over that chat's details, so Back leads to the details and then the chat;
    // the chat is pushed first unless it is already the top chat, and pages already over it give way.
    static func path(_ path: [ChatRoute], opening route: ChatRoute) -> [ChatRoute] {
        if route.isChat { return path.last == route ? path : path + [route] }
        let chatID = route.chatID
        var opened = topChat(in: path).flatMap { $0.chatID == chatID ? Array(path[...$0.index]) : nil } ?? path + [.chat(chatID)]
        opened.append(.details(chatID))
        if route != .details(chatID) { opened.append(route) }
        return opened
    }

    static func withoutPages(_ path: [ChatRoute]) -> [ChatRoute] {
        guard let top = topChat(in: path) else { return path }
        return Array(path[...top.index])
    }

    private static func topChat(in path: [ChatRoute]) -> (index: Int, chatID: String)? {
        guard let index = path.lastIndex(where: \.isChat) else { return nil }
        let chatID = path[index].chatID
        return path[(index + 1)...].allSatisfy { $0.chatID == chatID } ? (index, chatID) : nil
    }
}
