import Foundation
import MessagingCore
import XMPPProtocol

enum AccountNotice: Hashable {
    case noArchive, noKeyPublication

    func text(domain: String) -> String {
        switch self {
        case .noArchive: ArchiveConsentCopy.loss(.never) + " \(domain) doesn’t keep messages."
        case .noKeyPublication: "\(domain) can’t publish your encryption keys, so you can’t send messages."
        }
    }
}

enum ArchiveConsentCopy {
    // `kept` is what the server keeps now.
    static func loss(_ kept: XMPPArchivePreferences.Default) -> String {
        let missing = kept == .roster ? "Messages from people who aren’t your contacts" : "Messages"
        return missing + " sent while this \(ThisDevice.noun) is offline may be lost."
    }

    static func title(domain: String) -> String { "Keep all messages on \(domain)?" }

    static func message(_ kept: XMPPArchivePreferences.Default) -> String {
        loss(kept) + " To prevent that, your server can keep everything you send and receive, with who and when. It can’t read encrypted messages."
    }
}

extension AppModel {
    private static let publishingFeature = "http://jabber.org/protocol/pubsub#publish"

    var serverProfiles: ServerProfileMemory { ServerProfileMemory(defaults: preferences, streamProfiles: sessionDefaults) }

    var asksAboutArchive: Bool { archiveConsent.question != nil && (isDemo || session.receives) }

    // Nil when there is nothing to choose: the server keeps everything by itself, or was not asked yet.
    var archiveChoice: Bool? {
        guard let saved = archiveConsent.answer?.keepsAll ?? archiveConsent.question.map({ _ in false }) else { return nil }
        return archiveConsent.pending ?? saved
    }

    var archiveConsentMessage: String { ArchiveConsentCopy.message(archiveConsent.question ?? archiveConsent.answer?.original ?? .never) }

    // Features are saved before the session gets this far. Some servers publish without listing it, so that one shows
    // only once publishing failed.
    var accountNotices: [AccountNotice] {
        guard !isDemo, !accountID.isEmpty, session.isConnected || session.needsAttention,
              let features = serverProfiles.memory(account: accountID, stream: nil, uploadsFresh: false).features else { return [] }
        var notices: [AccountNotice] = []
        if !features.contains(ConnectionSetup.archiveFeature) { notices.append(.noArchive) }
        if session == .receiving, !features.contains(Self.publishingFeature) { notices.append(.noKeyPublication) }
        return notices
    }

    func refreshOwnAccount(_ account: String, client: XMPPClient) async {
        avatarChecked = []
        await loadOwnProfile(account: account, client: client)
        guard accountID == account else { return }
        await archiveConsent.check { try await client.archivePreferences() }
    }

    func keepMessagesOnServer(_ keeps: Bool) async {
        let account = accountID, domain = accountDomain, client = client, sample = isDemo
        do {
            try await archiveConsent.choose(keepsAll: keeps) { standard in
                if sample { return XMPPArchivePreferences(standard: standard) }
                guard let client else { throw XMPPClientError.notConnected }
                return try await client.setArchiveDefault(standard)
            }
        } catch {
            guard accountID == account else { return }
            let refused = error as? ArchiveConsent.Failure == .refused
            self.error = refused ? "\(domain) doesn’t let you change what it keeps." : "Couldn’t change what \(domain) keeps. Try again."
        }
    }

    #if DEBUG
    func showSampleReviews(account: String) async {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-demo-new-device") { ownDevices = OwnDeviceReview.sampleNotice(account: account) }
        if arguments.contains("-demo-own-device") { ownDevices = OwnDeviceReview.sampleDevices(account: account) }
        if arguments.contains("-demo-sign-in-paused") { signInPaused = true }
        if arguments.contains("-demo-archive") { await archiveConsent.check { XMPPArchivePreferences(standard: .never) } }
    }
    #endif
}
