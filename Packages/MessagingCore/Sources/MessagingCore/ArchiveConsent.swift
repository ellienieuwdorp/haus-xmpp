import Foundation
import Observation
import XMPPProtocol

/// Whether the account's server may keep every message, which catch-up and notifications depend on. A server that
/// already does is left alone; any other is changed only once the user agrees, asked once per account.
@MainActor @Observable public final class ArchiveConsent {
    public struct Answer: Equatable, Sendable {
        /// What the server does without the user's yes, and does again when they withdraw it. Never `always`.
        public let original: XMPPArchivePreferences.Default
        public let keepsAll: Bool
    }

    public enum Failure: Error { case refused, unavailable }

    /// What the server does now, while the user has not answered yet.
    public private(set) var question: XMPPArchivePreferences.Default?
    public private(set) var answer: Answer?
    /// The choice being sent to the server.
    public private(set) var pending: Bool?
    // A first yes was sent and not answered, so the server may keep everything. Saved without `keepsAll`.
    @ObservationIgnored private var unsettled = false
    @ObservationIgnored private var account = ""
    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults) { self.defaults = defaults }

    nonisolated static func key(_ account: String) -> String { "archiveConsent.\(account)" }

    public func select(account: String) {
        self.account = account
        pending = nil
        let saved = defaults.dictionary(forKey: Self.key(account))
        let original = (saved?["original"] as? String).flatMap(XMPPArchivePreferences.Default.init)
        answer = original.flatMap { original in (saved?["keepsAll"] as? Bool).map { Answer(original: original, keepsAll: $0) } }
        question = answer == nil ? original : nil
        unsettled = question != nil
    }

    /// On every connection, so a change made by another client shows. Only an account without an answer is asked.
    public func check(read: () async throws -> XMPPArchivePreferences) async {
        guard !account.isEmpty, !unsettled else { return }
        let asked = account, known = answer
        guard let found = try? await read().standard, account == asked, pending == nil, !unsettled, answer == known else { return }
        if let known { save(Answer(original: found == .always ? known.original : found, keepsAll: found == .always), for: asked) }
        else { question = found == .always ? nil : found }
    }

    /// A no stays on this device unless the server may have heard a yes.
    public func choose(keepsAll: Bool, set: (XMPPArchivePreferences.Default) async throws -> XMPPArchivePreferences) async throws {
        guard pending == nil, let original = question ?? answer?.original else { return }
        guard keepsAll || unsettled || answer?.keepsAll == true else { return save(Answer(original: original, keepsAll: false), for: account) }
        let asked = account, wanted = keepsAll ? .always : original
        if question != nil {
            unsettled = true
            defaults.set(["original": original.rawValue], forKey: Self.key(asked))
        }
        pending = keepsAll
        defer { if account == asked { pending = nil } }
        let failure: Failure
        do {
            let applied = try await set(wanted).standard
            guard applied != wanted else { return save(Answer(original: original, keepsAll: keepsAll), for: asked) }
            // The server's policy applied something the user was not asked about.
            if applied != original { _ = try await set(original) }
            failure = .refused
        } catch XMPPIQError.stanza(let condition) where Self.isRefusal(condition) { failure = .refused } catch { failure = .unavailable }
        // A refused yes is not asked again; a refused withdrawal leaves the server keeping everything.
        if failure == .refused { save(Answer(original: original, keepsAll: !keepsAll), for: asked) }
        if account == asked { throw failure }
    }

    private static func isRefusal(_ condition: String) -> Bool {
        ["feature-not-implemented", "service-unavailable", "forbidden", "not-allowed", "item-not-found"].contains(condition)
    }

    // Another account may be selected by now.
    private func save(_ answer: Answer, for account: String) {
        defaults.set(["original": answer.original.rawValue, "keepsAll": answer.keepsAll], forKey: Self.key(account))
        guard self.account == account else { return }
        question = nil
        unsettled = false
        self.answer = answer
    }
}
