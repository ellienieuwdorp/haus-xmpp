import Foundation
import Testing
import XMPPProtocol
@testable import MessagingCore

@MainActor struct ArchiveConsentTests {
    private let account = "alice@example.org"
    private let defaults: UserDefaults

    init() throws {
        let suite = "haus.xmpp.tests.archiveConsent.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
    }

    private func consent() -> ArchiveConsent {
        let consent = ArchiveConsent(defaults: defaults)
        consent.select(account: account)
        return consent
    }

    private func applied(_ standard: XMPPArchivePreferences.Default) -> XMPPArchivePreferences { XMPPArchivePreferences(standard: standard) }

    @Test func aNoIsRememberedAndChangesNothingOnTheServer() async throws {
        let first = consent()
        await first.check { applied(.roster) }
        #expect(first.question == .roster)
        try await first.choose(keepsAll: false) { _ in Issue.record("a no reached the server"); return applied(.never) }

        let relaunched = consent()
        await relaunched.check { applied(.roster) }
        #expect(relaunched.question == nil)
        #expect(relaunched.answer == .init(original: .roster, keepsAll: false))
        // Another client's choice shows, and is not asked about.
        await relaunched.check { applied(.always) }
        #expect(relaunched.question == nil && relaunched.answer == .init(original: .roster, keepsAll: true))
    }

    @Test func aYesCanBeTakenBackToWhatTheServerDidBefore() async throws {
        let consent = consent()
        await consent.check { applied(.roster) }
        var sent: [XMPPArchivePreferences.Default] = []
        try await consent.choose(keepsAll: true) { sent.append($0); return applied($0) }
        #expect(consent.answer == .init(original: .roster, keepsAll: true))
        try await consent.choose(keepsAll: false) { sent.append($0); return applied($0) }
        #expect(sent == [.always, .roster])
        #expect(consent.answer == .init(original: .roster, keepsAll: false))
    }

    @Test func onlyAServerThatKeepsLessIsAskedAbout() async {
        let consent = consent()
        await consent.check { throw XMPPIQError.stanza(condition: "feature-not-implemented") }
        await consent.check { applied(.always) }
        #expect(consent.question == nil && consent.answer == nil)
        await consent.check { applied(.never) }
        #expect(consent.question == .never)
        // Agreed to on another device meanwhile.
        await consent.check { applied(.always) }
        #expect(consent.question == nil && consent.answer == nil)
    }

    // The server may have applied a yes whose answer was lost.
    @Test func aNoAfterAnUnansweredYesReachesTheServer() async throws {
        let first = consent()
        await first.check { applied(.never) }
        await #expect(throws: ArchiveConsent.Failure.unavailable) { try await first.choose(keepsAll: true) { _ in throw XMPPClientError.timedOut } }
        #expect(first.question == .never && first.pending == nil)

        let relaunched = consent()
        await relaunched.check { applied(.always) }
        #expect(relaunched.question == .never)
        var sent: [XMPPArchivePreferences.Default] = []
        try await relaunched.choose(keepsAll: false) { sent.append($0); return applied($0) }
        #expect(sent == [.never] && relaunched.answer == .init(original: .never, keepsAll: false))
    }

    // The server's policy may apply something else (XEP-0441 §2.3).
    @Test func aRefusedYesLeavesTheServerAsItWasAndIsNotAskedAgain() async {
        let consent = consent()
        await consent.check { applied(.never) }
        var sent: [XMPPArchivePreferences.Default] = []
        await #expect(throws: ArchiveConsent.Failure.refused) {
            try await consent.choose(keepsAll: true) { sent.append($0); return applied($0 == .always ? .roster : $0) }
        }
        #expect(sent == [.always, .never])
        #expect(consent.question == nil && consent.answer == .init(original: .never, keepsAll: false))
    }

    @Test func anAnswerStaysWithTheAccountItWasFor() async throws {
        let consent = consent()
        await consent.check {
            consent.select(account: "bob@example.org")
            return applied(.never)
        }
        #expect(consent.question == nil && consent.answer == nil)
        await consent.check { applied(.never) }
        try await consent.choose(keepsAll: true) {
            consent.select(account: account)
            return applied($0)
        }
        #expect(consent.answer == nil)
        consent.select(account: "bob@example.org")
        #expect(consent.answer == .init(original: .never, keepsAll: true))
    }
}
