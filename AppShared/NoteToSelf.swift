import Foundation

// The account's own chat: a direct chat with the account's bare JID. Only its own devices write there, so it has no
// contact, mute, block, receipts or chat states. Search also finds it by its words and the account's address.
enum NoteToSelf {
    static let title = "Note to Self"
    static let subtitle = "Only you"
    static let devicesTitle = "Your Devices"
    static var keptStatus: String { "Saved on this \(ThisDevice.noun)" }
    static var thisDeviceOnly: String { "Only on this \(ThisDevice.noun)" }
    #if os(macOS)
    static let thisDeviceSymbol = "desktopcomputer"
    #else
    static let thisDeviceSymbol = "iphone"
    #endif

    static func isSelfChat(_ chatID: String, accountID: String) -> Bool {
        !accountID.isEmpty && chatID == accountID
    }

    static func matches(_ query: String, accountID: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return [title, "notes", "self", accountID].contains { $0.localizedStandardContains(query) }
    }

    static func isOwnAddress(_ typed: String, accountID: String) -> Bool {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return !accountID.isEmpty && typed.compare(accountID, options: .caseInsensitive) == .orderedSame
    }
}
