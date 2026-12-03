import Foundation

// The two one-time pin tips, per account: the suggestion card at zero pins and the "hold a pin" pill at the second pin.
// The open log keeps the start of each day a chat was opened, for the last `window` days only.
struct PinTipsRecord: Codable, Equatable {
    var suggestionDone = false
    var holdTipDone = false
    var opens: [String: [Date]] = [:]

    static let days = 3
    static let window = 7

    // Logged only while the suggestion can still come, so the log stops growing once it is answered.
    mutating func recordOpen(_ chatID: String, at now: Date, calendar: Calendar) {
        guard !suggestionDone else { return }
        let day = calendar.startOfDay(for: now)
        let start = Self.windowStart(now, calendar: calendar)
        opens = opens.compactMapValues { days in
            let kept = days.filter { $0 >= start }
            return kept.isEmpty ? nil : kept
        }
        if !(opens[chatID] ?? []).contains(day) { opens[chatID, default: []].append(day) }
    }

    // The unpinned chat opened on three different days of the last seven, at zero pins and only until answered. Of
    // several, the one opened on most days, then the latest.
    func suggestion(pinCount: Int, unpinned: Set<String>, now: Date, calendar: Calendar) -> String? {
        guard !suggestionDone, pinCount == 0 else { return nil }
        let start = Self.windowStart(now, calendar: calendar)
        let candidates: [(id: String, count: Int, latest: Date)] = opens.compactMap { entry in
            guard unpinned.contains(entry.key) else { return nil }
            let recent = Set(entry.value.filter { $0 >= start })
            guard recent.count >= Self.days, let latest = recent.max() else { return nil }
            return (id: entry.key, count: recent.count, latest: latest)
        }
        return candidates.max { ($0.count, $0.latest, $1.id) < ($1.count, $1.latest, $0.id) }?.id
    }

    func showsHoldTip(pinCount: Int) -> Bool { !holdTipDone && pinCount >= 2 }

    private static func windowStart(_ now: Date, calendar: Calendar) -> Date {
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -(window - 1), to: today) ?? today
    }
}

// Reads and writes an account's record in the app's preferences; `now` is the clock tests drive.
struct PinTipsStore {
    let account: String
    let defaults: UserDefaults
    var now: () -> Date = { .now }
    var calendar = Calendar.current

    static func key(_ account: String) -> String { "pinTips." + account }

    var record: PinTipsRecord {
        guard !account.isEmpty, let data = defaults.data(forKey: Self.key(account)),
              let record = try? JSONDecoder().decode(PinTipsRecord.self, from: data) else { return PinTipsRecord() }
        return record
    }

    func suggestion(pinCount: Int, unpinned: Set<String>) -> String? {
        record.suggestion(pinCount: pinCount, unpinned: unpinned, now: now(), calendar: calendar)
    }

    func showsHoldTip(pinCount: Int) -> Bool { record.showsHoldTip(pinCount: pinCount) }

    func recordOpen(_ chatID: String) {
        let calendar = calendar, now = now()
        update { $0.recordOpen(chatID, at: now, calendar: calendar) }
    }

    // Not Now and Pin both answer it for good; the open log goes with it.
    func finishSuggestion() { update { $0.suggestionDone = true; $0.opens = [:] } }

    func finishHoldTip() { update { $0.holdTipDone = true } }

    private func update(_ change: (inout PinTipsRecord) -> Void) {
        guard !account.isEmpty else { return }
        var next = record
        change(&next)
        guard next != record, let data = try? JSONEncoder().encode(next) else { return }
        defaults.set(data, forKey: Self.key(account))
    }
}
