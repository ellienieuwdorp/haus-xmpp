import MessageStore

enum ContactName {
    static func display(for address: String, title: String?) -> String {
        if let title, !title.isEmpty, title != address { return title }
        return PeerNames.fallback(for: address)
    }
}
