import MessageStore
import Observation

/// The unsent texts of every chat, each under its own account. Composers write here on every keystroke; the store gets
/// them at most once per `interval` while someone types, and at once from `save`.
@MainActor @Observable public final class ChatDrafts {
    struct Key: Hashable {
        let account: String, chat: String
    }

    /// Rises when a draft changed other than by typing, so a composer already open can show it.
    public private(set) var revision = 0
    // Weak, so a store closed for a restore or a transfer is let go.
    @ObservationIgnored private weak var store: MessageStore?
    @ObservationIgnored private var account: String?
    @ObservationIgnored private var loads = 0
    @ObservationIgnored private var texts: [Key: String] = [:]
    // Differ from the store, or may; kept until a write succeeded.
    @ObservationIgnored private var unsaved: Set<Key> = []
    // Taken by a send whose message is not stored yet. The store keeps the text meanwhile, so these are not saved.
    @ObservationIgnored private var sending: [Key: String] = [:]
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var writing = Task<Void, Never> {}
    @ObservationIgnored private let clock: any Clock<Duration>
    static let interval: Duration = .seconds(1)

    public init(clock: any Clock<Duration> = ContinuousClock()) { self.clock = clock }

    public func draft(account: String, chat: String) -> ChatDraft { ChatDraft(drafts: self, key: Key(account: account, chat: chat)) }

    /// Reads the account's saved drafts, unless this store's were read last. Only text not saved yet outlives a change of
    /// account or store.
    public func load(from store: MessageStore, account: String) async throws {
        guard self.store !== store || self.account != account else { return }
        loads += 1
        let load = loads
        await writing.value
        let saved = try await store.drafts(accountID: account)
        guard load == loads else { return }
        self.store = store
        self.account = account
        texts = texts.filter { unsaved.contains($0.key) || sending[$0.key] != nil }
        for (chat, text) in saved where texts[Key(account: account, chat: chat)] == nil { texts[Key(account: account, chat: chat)] = text }
        revision += 1
        save()
    }

    /// Writes what is not saved yet; the task ends once it and every earlier write did. A failed write waits for the next.
    @discardableResult public func save() -> Task<Void, Never> {
        timer?.cancel()
        timer = nil
        let rows = unsaved.filter { sending[$0] == nil }.map { (key: $0, text: texts[$0] ?? "") }
        guard let store, !rows.isEmpty else { return writing }
        writing = Task { [writing] in
            await writing.value
            for (key, text) in rows {
                let draft = text.allSatisfy(\.isWhitespace) ? nil : text
                guard (try? await store.saveDraft(accountID: key.account, chatID: key.chat, text: draft)) != nil else { continue }
                if texts[key, default: ""] == text { unsaved.remove(key) }
            }
        }
        return writing
    }

    func text(_ key: Key) -> String { texts[key] ?? "" }

    func update(_ key: Key, _ text: String) {
        guard texts[key, default: ""] != text else { return }
        texts[key] = text
        saveSoon(key)
    }

    func take(_ key: Key, _ text: String) -> Task<Void, Never> {
        update(key, text)
        let saved = save()
        sending[key] = text
        return saved
    }

    func sent(_ key: Key) {
        guard sending.removeValue(forKey: key) != nil else { return }
        unsaved.insert(key)
        save()
    }

    func returned(_ key: Key) {
        guard let text = sending.removeValue(forKey: key) else { return }
        if texts[key, default: ""].isEmpty, !text.isEmpty {
            texts[key] = text
            revision += 1
        }
        unsaved.insert(key)
        save()
    }

    private func saveSoon(_ key: Key) {
        unsaved.insert(key)
        guard timer == nil else { return }
        timer = Task { [weak self, clock] in
            guard (try? await clock.sleep(for: Self.interval)) != nil else { return }
            self?.save()
        }
    }
}

/// One chat's unsent text, for the account whose composer holds it.
@MainActor public struct ChatDraft {
    let drafts: ChatDrafts
    let key: ChatDrafts.Key

    public var text: String { drafts.text(key) }
    public func update(_ text: String) { drafts.update(key, text) }
    /// A send takes `text` out of the composer. Await the task before the message is stored: from then on the store holds
    /// `text` until `sent`, or until `returned` when the send came to nothing.
    public func take(_ text: String) -> Task<Void, Never> { drafts.take(key, text) }
    /// The message was stored and its draft removed with it (`MessageStore.enqueueOutgoing`).
    public func sent() { drafts.sent(key) }
    /// Ends a `take`: a text that was never `sent` is the draft again, unless something was typed since.
    public func returned() { drafts.returned(key) }
}
