import Foundation
import os

/// The account a long operation works for, captured before its first `await` and checked before it acts on the result.
/// Signing out or selecting another account supersedes it, also for good when the same account signs in again. A
/// reconnect, which rotates `SessionEngine.generation`, does not. It can be checked anywhere, a store transaction included.
public struct AccountScope: Sendable {
    public enum Failure: Error { case superseded }

    struct Session {
        var generation = 0
        var isEnding = false
    }

    public let accountID: String
    // None for what starts while the account signs out.
    let sessionGeneration: Int?
    let current: OSAllocatedUnfairLock<Session>

    public var isCurrent: Bool { current.withLock { $0.generation } == sessionGeneration }
    @Sendable public func check() throws { guard isCurrent else { throw Failure.superseded } }
}

extension SessionEngine {
    public var accountScope: AccountScope {
        AccountScope(accountID: account, sessionGeneration: accountSession.withLock { $0.isEnding ? nil : $0.generation }, current: accountSession)
    }

    /// The first step of a sign-out and of an account switch: supersedes every scope and the connection's work. Scopes
    /// are refused until an account is selected, except the returned one, which is the sign-out's own.
    public func endAccountSession() -> AccountScope {
        generation = UUID()
        startAccountSession()
        let scope = accountScope
        accountSession.withLock { $0.isEnding = true }
        return scope
    }

    /// An account was selected, possibly the one that just signed out.
    public func accountSelected() {
        if accountSession.withLock({ $0.isEnding }) { startAccountSession() }
    }

    func startAccountSession() { accountSession.withLock { $0 = .init(generation: $0.generation + 1) } }
}
