import Foundation
import XMPPProtocol

/// Which accounts had their saved password refused. Trying it again on every push could make the server lock the
/// account, so unattended sign-ins hold off until the app itself signs in. Kept in the App Group's defaults, for every
/// process; without defaults nothing is remembered.
// Unchecked: `UserDefaults` is thread-safe, and processes share an App Group suite through it.
public struct RejectedPasswordMemory: @unchecked Sendable {
    private let defaults: UserDefaults?
    private let savedPassword: @Sendable (_ account: String) -> String?

    public init(defaults: UserDefaults? = nil, savedPassword: @escaping @Sendable (_ account: String) -> String? = { _ in nil }) {
        self.defaults = defaults; self.savedPassword = savedPassword
    }

    private static func key(_ account: String) -> String { "rejectedPassword.\(account)" }

    /// Call it under the transport lease, so each process sees the last sign-in's result. An unattended one throws
    /// `authenticationFailed` without connecting while the saved password is refused.
    @discardableResult
    public func signIn<Session: Sendable>(account: String, password: String, unattended: Bool,
                                          connect: @Sendable () async throws -> Session) async throws -> Session {
        if unattended, defaults?.bool(forKey: Self.key(account)) == true { throw XMPPClientError.authenticationFailed }
        do {
            let session = try await connect()
            forget(account: account)
            return session
        } catch XMPPClientError.authenticationFailed {
            // A mistyped password, or one replaced while it was being tried, says nothing about the saved one.
            if savedPassword(account) == password { defaults?.set(true, forKey: Self.key(account)) }
            throw XMPPClientError.authenticationFailed
        }
    }

    public func forget(account: String) { defaults?.removeObject(forKey: Self.key(account)) }
}

extension BackgroundAccount {
    func connect(_ client: XMPPClient) async throws {
        try await rejectedPasswords.signIn(account: accountID, password: password, unattended: true) {
            try await client.connect(route: route, domain: domain, username: username, password: password, pin: pin)
        }
    }
}
