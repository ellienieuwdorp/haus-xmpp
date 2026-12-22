import Foundation
import MessageStore
import MessagingCore
import XMPPProtocol

// A new attempt that fails for the same reason is a new problem, so VoiceOver reads it again.
struct SignInProblem: Equatable {
    let text: String
    private let attempt = UUID()
}

extension AppModel {
    var isSettlingConnection: Bool {
        wantsConnection && !session.isReady && !connectionNeedsAttention && (!signInPaused || session.isConnecting)
    }

    // A retry that fails as before changes nothing.
    func signInFailed(_ text: String, manual: Bool) {
        if manual || signInProblem?.text != text { signInProblem = SignInProblem(text: text) }
    }

    // Whether the connection may be tried again.
    func signInFailed(_ error: any Error, account: String, manual: Bool, token: UUID) async -> Bool {
        let message = Self.failureMessage(for: error)
        if manual, await forgetUnusedAccount(account) {
            signInFailed(message, manual: true)
            return false
        }
        guard engine.generation == token else { return false }
        // A server that signs in another account is not retried either: the entered address needs a look.
        if Self.isAuthenticationFailure(error) || error is XMPPIdentityError {
            authenticationRejected = true
            signInRequested = true
            signInPaused = false
        } else if case XMPPClientError.authenticationDowngrade = error {
            pauseSignIn(announced: !manual)
        }
        signInFailed(message, manual: manual)
        return true
    }

    // While an account is selected the app offers neither sign-in, samples nor a restore, so one that never signed in here
    // is not kept.
    func forgetUnusedAccount(_ account: String) async -> Bool {
        guard let store, let used = try? await store.storedAccountIDs(), !used.contains(account), accountID == account else { return false }
        await signOut()
        return accountID.isEmpty
    }

    // UI test sessions never touch the Keychain, so they sign in without FAST.
    func signInConfiguration(_ account: String, carbons: Bool) -> XMPPSASL2Configuration {
        SharedSession.sasl2(accountID: account, carbons: carbons, tokens: testSessionID == nil ? FastTokenKeychain() : nil, defaults: sessionDefaults)
    }

    var rejectedPasswords: RejectedPasswordMemory { testSessionID == nil ? SharedSession.rejectedPasswords : RejectedPasswordMemory() }

    // After the sign-out's quiesce: a sign-in that was in flight saved nothing once the tombstone stood; this covers one
    // that saved just before it.
    func forgetFastToken(of account: String) -> String? {
        guard testSessionID == nil, (try? FastTokenKeychain.remove(account: account)) == nil else { return nil }
        return "Background credentials could not be safely removed. Please retry signing out."
    }

    func streamRefused(_ error: XMPPStreamError) { reconnection.refused(error) }

    // The thrown error can arrive before the client's events, so the next delay must know of it here too.
    func connectFailed(_ error: any Error) -> String {
        if let error = error as? XMPPStreamError { reconnection.refused(error) }
        return Self.failureMessage(for: error)
    }

    func networkPathChanged(usable: Bool) {
        linkPreviewCenter.hasNetwork = usable
        engine.networkPathChanged(usable: usable)
        if usable { networkBecameReachable() }
    }

    func resumeConnecting(_ transition: LifecycleTransition, userReturned: Bool) {
        if userReturned { reconnection.userReturned() }
        if userReturned || transition.resumesTransport { networkBecameReachable() }
    }

    var connectionTakenOver: Bool { reconnection.awaitsUser }

    nonisolated static func isAuthenticationFailure(_ error: any Error) -> Bool {
        switch error as? XMPPClientError {
        case .authenticationFailed, .serverUnverified, .authenticationUnavailable: true
        default: false
        }
    }

    nonisolated static func failureMessage(for error: any Error) -> String {
        switch error {
        case XMPPClientError.authenticationFailed, XMPPClientError.serverUnverified: "The password was not accepted."
        case XMPPClientError.authenticationUnavailable: "The server does not offer a sign-in method this app supports."
        case XMPPClientError.authenticationDowngrade:
            "The server no longer offers the secure sign-in this account used before, so the password was not sent. "
                + "Sign out and in again only if the server’s operator made this change."
        case XMPPClientError.authenticationRetryable: "The server could not check the password right now."
        case XMPPClientError.encryptionUnavailable: "The server did not offer an encrypted connection."
        case XMPPClientError.serviceNotOffered: "This domain does not offer XMPP service."
        case XMPPClientError.unexpectedProtocol: "The server sent a reply this app cannot accept."
        case let error as XMPPStreamError: error.summary + "."
        case XMPPClientError.timedOut: "The server did not respond."
        case MessageStoreError.transportOwnedElsewhere:
            "Another process is still using this account’s storage. Try again in a moment."
        case is SignOutCleanup.Owed: "Couldn’t finish signing out this account. Try again."
        case is CancellationError: "Connection cancelled."
        case XMPPIdentityError.boundAccountMismatch: "The server signed in a different account than the one entered."
        default: "Could not reach the server."
        }
    }
}
