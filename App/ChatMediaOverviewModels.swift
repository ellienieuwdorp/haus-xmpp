import Foundation
import MessageStore

enum ChatMediaTab: String, CaseIterable, Identifiable, Sendable {
    case media, links, docs

    var id: Self { self }

    var title: String {
        switch self {
        case .media: "Media"
        case .links: "Links"
        case .docs: "Docs"
        }
    }

    var kind: ChatLibraryKind {
        switch self {
        case .media: .media
        case .links: .links
        case .docs: .documents
        }
    }

    var emptyLine: String {
        switch self {
        case .media: "No media"
        case .links: "No links"
        case .docs: "No documents"
        }
    }

    var failedLine: String {
        switch self {
        case .media: "Couldn’t load media"
        case .links: "Couldn’t load links"
        case .docs: "Couldn’t load documents"
        }
    }
}

// The tab each chat's overview showed last, for this run of the app only.
@MainActor enum ChatMediaTabMemory {
    private static var tabs: [String: ChatMediaTab] = [:]

    static func tab(account: String, chat: String) -> ChatMediaTab { tabs[account + "|" + chat] ?? .media }
    static func remember(_ tab: ChatMediaTab, account: String, chat: String) { tabs[account + "|" + chat] = tab }
}

struct ChatMediaMonth<Item>: Identifiable {
    let start: Date
    let title: String
    // Newest first.
    let items: [Item]

    var id: Date { start }
}

enum ChatMediaFormat {
    // `items` come oldest first, as a library holds them; months and the items in each come newest first.
    static func months<Item>(_ items: [Item], date: (Item) -> Date, calendar: Calendar, locale: Locale) -> [ChatMediaMonth<Item>] {
        var months: [ChatMediaMonth<Item>] = []
        var current: (start: Date, items: [Item])?
        for item in items.reversed() {
            let start = calendar.dateInterval(of: .month, for: date(item))?.start ?? date(item)
            if current?.start == start {
                current?.items.append(item)
            } else {
                if let current { months.append(month(current.start, current.items, calendar: calendar, locale: locale)) }
                current = (start, [item])
            }
        }
        if let current { months.append(month(current.start, current.items, calendar: calendar, locale: locale)) }
        return months
    }

    private static func month<Item>(_ start: Date, _ items: [Item], calendar: Calendar, locale: Locale) -> ChatMediaMonth<Item> {
        var style = Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        style = style.month(.wide).year()
        return ChatMediaMonth(start: start, title: start.formatted(style), items: items)
    }

    // Legacy media can arrive without a size.
    static func size(_ bytes: Int) -> String? {
        bytes > 0 ? ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) : nil
    }

    // A group's sender is the occupant's address, whose resource is the nickname.
    static func sender(_ senderID: String, isOutgoing: Bool, isGroup: Bool, chatTitle: String) -> String {
        if isOutgoing { return "You" }
        guard isGroup else { return chatTitle }
        if let slash = senderID.firstIndex(of: "/") {
            let nick = senderID[senderID.index(after: slash)...]
            if !nick.isEmpty { return String(nick) }
        }
        return ContactName.display(for: senderID, title: nil)
    }

    // VoiceOver's reading of one grid item: what it is, who sent it and when.
    static func mediaLabel(isVideo: Bool, seconds: TimeInterval?, sender: String, day: String) -> String {
        var kind = isVideo ? "Video" : "Photo"
        if isVideo, let seconds, !MediaDuration.spokenLabel(seconds).isEmpty { kind += ", " + MediaDuration.spokenLabel(seconds) }
        return "\(kind), from \(sender), \(day)"
    }

    static func day(_ date: Date, calendar: Calendar, locale: Locale, style: Date.FormatStyle.DateStyle) -> String {
        date.formatted(Date.FormatStyle(date: style, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
    }

    // The second line of a document row: size, sender and day, each left out when unknown.
    static func documentDetail(size bytes: Int, sender: String, date: Date, calendar: Calendar, locale: Locale) -> String {
        [size(bytes), sender, day(date, calendar: calendar, locale: locale, style: .abbreviated)].compactMap { $0 }.joined(separator: " · ")
    }

    static func documentSymbol(mediaType: String, name: String) -> String {
        let type = mediaType.lowercased(), suffix = (name as NSString).pathExtension.lowercased()
        if type == "application/pdf" || suffix == "pdf" { return "doc.richtext" }
        if type.hasPrefix("audio/") { return "waveform" }
        if type.hasPrefix("text/") { return "doc.plaintext" }
        if ["zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "tar"].contains(suffix) || type.contains("zip") { return "doc.zipper" }
        if ["xls", "xlsx", "numbers", "csv", "ods"].contains(suffix) { return "tablecells" }
        if ["ppt", "pptx", "key", "odp"].contains(suffix) { return "rectangle.on.rectangle" }
        return "doc"
    }

    // A link's row: the preview's title and summary over the host, or the address, which names the host itself.
    static func linkLines(_ url: URL, preview: TimelineLinkPreview?) -> (title: String, summary: String?, host: String?) {
        func text(_ value: String?) -> String? {
            value.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let title = text(preview?.title) else { return (url.absoluteString, text(preview?.summary), nil) }
        return (title, text(preview?.summary), preview?.host)
    }
}

// What a tap on a file does.
enum ChatMediaAction: Equatable {
    case open(URL)
    case download
    // A download is running.
    case wait
    // Nothing a tap can do: the file is too large, its body did not match, or it has no address to fetch.
    case unavailable

    static func decide(localFile: URL?, attachment: StoredAttachment?, download: AttachmentDownloadState?) -> ChatMediaAction {
        if let localFile { return .open(localFile) }
        guard let attachment, attachment.url != nil, attachment.uploadState == nil else { return .unavailable }
        switch download {
        case .loading: return .wait
        case .mismatch, .tooLarge: return .unavailable
        case .tapToDownload, .failed, nil: return .download
        }
    }
}

// Arrow keys over month sections laid out in rows of `columns`; positions are flat indices in reading order, and nil
// leaves focus where it is.
enum ChatMediaGridFocus {
    enum Move { case left, right, up, down }

    static func step(from index: Int?, _ move: Move, columns: Int, sections: [Int]) -> Int? {
        let count = sections.reduce(0, +)
        guard count > 0, columns > 0 else { return nil }
        guard let index, (0..<count).contains(index) else { return 0 }
        var section = 0, first = 0
        while index >= first + sections[section] { first += sections[section]; section += 1 }
        let position = index - first, column = position % columns
        switch move {
        case .left: return index > 0 ? index - 1 : nil
        case .right: return index + 1 < count ? index + 1 : nil
        case .up:
            if position >= columns { return index - columns }
            guard let previous = sections[..<section].lastIndex(where: { $0 > 0 }) else { return nil }
            let size = sections[previous], start = sections[..<previous].reduce(0, +)
            let lastRow = (size - 1) / columns * columns
            return start + min(lastRow + column, size - 1)
        case .down:
            let size = sections[section]
            if position / columns < (size - 1) / columns { return first + min(position + columns, size - 1) }
            guard let next = sections.indices.dropFirst(section + 1).first(where: { sections[$0] > 0 }) else { return nil }
            return sections[..<next].reduce(0, +) + min(column, sections[next] - 1)
        }
    }
}
