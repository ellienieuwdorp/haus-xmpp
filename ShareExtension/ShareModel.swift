import Foundation
import MessageStore
import MessagingCore
import Observation
import OMEMO
import os
import UniformTypeIdentifiers
import XMPPProtocol
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// Writes go through `OutgoingEnqueue` into the shared store, which needs no transport lease, so a share is queued
// before anything sends. The iPhone then sends under the lease while the sheet is up; the Mac rings the running app,
// which owns the lease. Nothing here migrates the store, accepts trust or sends plaintext.
@MainActor @Observable final class ShareModel {
    typealias Delivery = ShareRules.Delivery
    typealias Preparation = ShareRules.Preparation

    private(set) var phase = Phase.loading
    private(set) var chats: [ShareRules.Chat] = []
    private(set) var items: [SharedItem] = []
    private(set) var skippedFiles = 0
    private(set) var unreadableItems = 0
    private(set) var prepared: [UUID: Preparation] = [:]
    var selection: [String] = []
    var text = ""
    var search = ""
    private(set) var suggested: String?
    private(set) var deliveries: [String: Delivery] = [:]
    private(set) var outcomeNote: String?
    private(set) var failureReasons: [String: String] = [:]
    private(set) var avatars: [String: PlatformImage] = [:]

    private var root: URL?
    private(set) var store: MessageStore?
    private var encryption: OMEMOService?
    private var account: NotificationAccount?
    private var accountID = ""
    private var blocklist = XMPPBlocklist()
    private var uploadService: XMPPUploadService?
    private var filesAccepted: Bool?
    private var roomMembers: [String: [String]] = [:]
    private var contactLinks: [String: ContactLink] = [:]
    private var names = PeerNames()
    private var preparedFiles: [UUID: PreparedAttachment] = [:]
    private let preparation = AttachmentQueue()
    private var sendTask: Task<Void, Never>?
    private var session: ShareSession?
    private var sessionTask: Task<[String: ShareItemState], Never>?
    private var donation: Task<Void, Never>?
    private var closing = false
    // Between `suspend` and `resume`.
    private var away = false
    private let sources: Sources
    private static let log = Logger(subsystem: "haus.xmpp.ios", category: "share")

    #if DEBUG
    static let queueOnlyKey = "debug.shareQueueOnly"
    #endif
    // Also bounds how long the iPhone stays connected once it has the lease.
    static let leaseWait: Duration = .seconds(3)
    static let sendBudget: Duration = .seconds(25)
    static let macWatch: Duration = .seconds(6)
    // Bounds how long closing waits for donations before the store closes under them (`mayDonate`).
    static let donationWait: Duration = .seconds(2)
    // How long an expiring activity waits for the lease release. The socket is closed first, so what is left is
    // joining tasks and SQLite work, which takes milliseconds; the rest is margin for a slow device.
    nonisolated static let expiryWait: Duration = .milliseconds(1500)

    init(sources: Sources = Sources()) { self.sources = sources }

    var files: [SharedItem] { items.filter(\.isFile) }
    var hasFiles: Bool { !files.isEmpty }
    var attachmentLimit: Int { AttachmentTransfer.plaintextLimit(serverMaximum: uploadService?.maximumFileSize) }
    var listedChats: [ShareRules.Chat] { ShareRules.listed(chats, search: search) }
    var selectedChats: [ShareRules.Chat] { selection.compactMap { id in chats.first { $0.id == id } } }
    var isPreparing: Bool { prepared.values.contains(.preparing) || offer != nil }
    var offer: AttachmentPreparer.Shortening? { files.lazy.compactMap { self.prepared[$0.id]?.offer }.first }
    var canSend: Bool {
        phase == .ready && !isPreparing
            && ShareRules.canSend(files: readyFiles.count, unsendableFiles: unsendableFiles.count, text: text, recipients: selection.count)
    }
    var hasUnsendableFiles: Bool { !unsendableFiles.isEmpty }
    private var readyFiles: [SharedItem] { files.filter { if case .ready = prepared[$0.id] { true } else { false } } }
    private var unsendableFiles: [SharedItem] { files.filter { if case .failed = prepared[$0.id] { true } else { false } } }

    func unavailableReason(_ chat: ShareRules.Chat) -> String? {
        ShareRules.unavailableReason(chat, hasFiles: hasFiles, filesAccepted: filesAccepted, isBlocked: !chat.isGroup && blocklist.blocks(chat.id))
    }

    var atRecipientLimit: Bool { selection.count >= ShareRules.maximumRecipients }

    func toggle(_ chat: ShareRules.Chat) {
        if let index = selection.firstIndex(of: chat.id) { selection.remove(at: index); return }
        guard unavailableReason(chat) == nil, !atRecipientLimit else { return }
        selection.append(chat.id)
    }

    func remove(_ item: SharedItem) {
        preparation.cancel(item.id)
        items.removeAll { $0.id == item.id }
        prepared[item.id] = nil
        preparedFiles[item.id] = nil
        if let file = item.file { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        // A chat that only lacked file support takes the rest.
        selection.removeAll { id in chats.first { $0.id == id }.map { unavailableReason($0) != nil } ?? true }
    }

    // Opens the store as the notification extension does: never a migration, never another install's data.
    func load(providers: [NSItemProvider], suggestedConversation: String?) async {
        SharedItemIntake.discardAll()
        do {
            let root = try await sources.directory()
            let account: NotificationAccount
            switch ShareAuthorization.check(groupRoot: root.deletingLastPathComponent(), load: sources.account) {
            case .success(let current): account = current
            case .failure(let refusal): return unavailable(refusal.message)
            }
            let store: MessageStore
            do { store = try MessageStore(url: root.appending(path: "messages.sqlite"), schema: .currentOnly) }
            catch MessageStoreError.upgradeRequired { return unavailable("Open Haus XMPP once to finish updating, then share again.") }
            let key = try sources.encryptionKey()
            let encryption = OMEMOService(store: store, protection: try StateProtection(key: key))
            self.root = root; self.store = store; self.encryption = encryption; self.account = account
            accountID = account.accountID
            blocklist = BlockedAddresses.load(accountID: accountID)
            let uploads = UploadServiceMemory(defaults: SharedSession.groupDefaults ?? .standard)
            uploadService = uploads.load(account: accountID)
            filesAccepted = uploads.hasAnswer(account: accountID) ? uploadService != nil : nil
            roomMembers = (try? await encryption.knownGroupRooms(account: accountID)) ?? [:]
            let stored = try await store.chats(accountID: accountID).filter { $0.id != accountID && $0.request == nil }
            let links = (try? await store.contactLinks(accountID: accountID)) ?? []
            contactLinks = Dictionary(links.map { ($0.jid, $0) }, uniquingKeysWith: { first, _ in first })
            names = try await store.peerNames(accountID: accountID)
            chats = stored.map { chat in
                let isGroup = roomMembers[chat.id] != nil
                // Rooms are never linked to a contact.
                let avatar = ContactLink.avatarHash(verified: chat.avatarHash, link: isGroup ? nil : contactLinks[chat.id])
                return ShareRules.Chat(id: chat.id, title: names.name(of: chat.id) ?? chat.title, isGroup: isGroup, isPinned: chat.isPinned,
                                       avatarHash: avatar, lastActivity: chat.lastMessage?.sentAt, encryption: .pending)
            }
        } catch {
            Self.log.error("share could not open storage: \(String(describing: type(of: error)), privacy: .public)")
            return unavailable(ShareAuthorization.Refusal.unreadable.message)
        }
        // The providers are read only by the intake from here on; their callbacks arrive on their own queues.
        nonisolated(unsafe) let providers = providers
        let intake = await SharedItemIntake.load(providers)
        items = intake.items
        skippedFiles = intake.skipped
        unreadableItems = intake.unreadable
        guard !items.isEmpty else { return unavailable("There's nothing here Haus XMPP can send.") }
        text = ShareRules.initialText(from: items)
        if let chat = ShareRules.suggestedChat(conversationIdentifier: suggestedConversation, accountID: accountID, chats: chats),
           unavailableReason(chat) == nil {
            suggested = chat.id
            selection = [chat.id]
        }
        phase = .ready
        for item in files { prepared[item.id] = .preparing }
        prepare(files, keepingFirst: nil)
        await loadEncryption()
    }

    private func unavailable(_ message: String) { phase = .unavailable(message) }

    // Refreshes the account's record so a connection uses the password just saved; a refusal writes nothing.
    private func authorize() -> Bool {
        guard let root else { return false }
        do { account = try sources.authorization(root: root, accountID: accountID).get() } catch {
            unavailable(error.message)
            return false
        }
        return true
    }

    private func loadEncryption() async {
        guard let encryption else { return }
        let account = accountID
        for index in chats.indices {
            let chat = chats[index]
            let knowledge: EncryptionKnowledge
            if chat.isGroup {
                let devices = try? await encryption.cachedGroupDevices(account: account, room: chat.id)
                knowledge = devices.map { .stored(DeviceTrustFacts(GroupChatState(members: roomMembers[chat.id] ?? [], devices: $0), account: account)) } ?? .pending
            } else {
                let overview = try? await encryption.overview(account: account, peer: chat.id)
                knowledge = overview.map { .stored(DeviceTrustFacts($0, peer: chat.id)) } ?? .pending
            }
            let state = ChatCapabilities.derive(isDemo: false, isGroup: chat.isGroup, knowledge: knowledge, reviewPending: false,
                                                groupJoined: true, uploadAvailable: uploadService != nil, sessionReady: false).encryption
            chats[index] = ShareRules.Chat(id: chat.id, title: chat.title, isGroup: chat.isGroup, isPinned: chat.isPinned,
                                           avatarHash: chat.avatarHash, lastActivity: chat.lastActivity, encryption: state)
        }
        // A chat whose state turned out unavailable cannot stay selected.
        selection.removeAll { id in chats.first { $0.id == id }.map { unavailableReason($0) != nil } ?? true }
        if let suggested, !selection.contains(suggested) { self.suggested = nil }
    }

    func loadAvatar(_ chat: ShareRules.Chat) {
        guard avatars[chat.id] == nil, let hash = chat.avatarHash, let root else { return }
        let account = accountID
        Task {
            let image = await Task.detached(priority: .userInitiated) {
                AvatarStore.image(at: AvatarStore.url(root: root, account: account, hash: hash), pixels: 120)
            }.value
            if let image { avatars[chat.id] = PlatformImage(cgImage: image) }
        }
    }

    func answer(_ offer: AttachmentPreparer.Shortening, accepted: Bool) {
        guard let item = files.first(where: { prepared[$0.id] == .tooLong(offer) }) else { return }
        prepared[item.id] = accepted ? .preparing : .failed(offer.declined)
        if accepted { prepare([item], keepingFirst: offer.seconds) }
    }

    // Re-encodes each file while the user picks a chat, so a file too large for the account shows on the review card
    // before Send.
    private func prepare(_ files: [SharedItem], keepingFirst first: Int?) {
        let limit = attachmentLimit
        for item in files {
            guard let file = item.file else { continue }
            preparation.enqueue(item.id, {
                try await AttachmentPreparer.prepare(fileURL: file, name: item.name, type: item.type, limit: limit, keepingFirst: first)
            }, done: { [weak self] result in
                guard let self, prepared[item.id] != nil else { return }
                if case .success(let ready) = result { preparedFiles[item.id] = ready }
                prepared[item.id] = Preparation(result)
            })
        }
    }

    // `finish` runs once nothing of this process is left running.
    func send() {
        guard canSend, let store, let encryption, let root, authorize() else { return }
        phase = .sending
        let recipients = selectedChats
        let files = readyFiles.compactMap { item in preparedFiles[item.id] }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = accountID, limit = attachmentLimit, sources = sources
        // The app may sign the account out between two messages.
        let authorize: @Sendable () throws -> Void = { _ = try sources.authorization(root: root, accountID: account).get() }
        let attachmentFiles = AttachmentFiles(directory: root, account: account)
        for chat in recipients { deliveries[chat.id] = .sending }
        sendTask = Task {
            var queued: [String: [String]] = [:]
            var failed: Set<String> = []
            for prepared in files {
                for chat in recipients {
                    do {
                        let message = try await OutgoingEnqueue.file(prepared, account: account, chatID: chat.id, limit: limit,
                                                                     store: store, files: attachmentFiles, encryption: encryption, authorize: authorize)
                        queued[chat.id, default: []].append(message.id)
                    } catch { failed.insert(chat.id) }
                }
            }
            preparedFiles = [:]
            if !body.isEmpty {
                for chat in recipients {
                    do {
                        let message = try await OutgoingEnqueue.text(body, account: account, chatID: chat.id, store: store, authorize: authorize)
                        queued[chat.id, default: []].append(message.id)
                    } catch { failed.insert(chat.id) }
                }
            }
            for chat in recipients where queued[chat.id] == nil { deliveries[chat.id] = .failed }
            if queued.isEmpty, !self.authorize() { return }
            guard !queued.isEmpty else { return settle(queued, of: recipients, states: [:], unsaved: failed) }
            donate(to: recipients.filter { queued[$0.id] != nil })
            OutboxRing.ring()
            let states = await deliver(queued, rooms: Set(recipients.filter(\.isGroup).map(\.id)))
            settle(queued, of: recipients, states: states, unsaved: failed)
        }
    }

    // The rows are already durable, so a lease held elsewhere, a lost connection or a dismissed sheet leaves them for
    // the app's next connection.
    private func deliver(_ queued: [String: [String]], rooms: Set<String>) async -> [String: ShareItemState] {
        let ids = queued.values.flatMap { $0 }
        #if os(iOS)
        guard let store, let encryption, let root, let account else { return [:] }
        let session = ShareSession(store: store, encryption: encryption, files: AttachmentFiles(directory: root, account: accountID),
                                   account: Self.backgroundAccount(account), uploadService: uploadService)
        self.session = session
        #if DEBUG
        // `-haus-share-queue-only` on the app's last launch: lab runs check that a share queued here sends from the app.
        if SharedSession.groupDefaults?.bool(forKey: ShareModel.queueOnlyKey) == true { return await ShareStateReader(store: store, accountID: accountID).states(ids) }
        #endif
        // Expiring, the activity hard-closes the connection and blocks until the lease is released and the store closed.
        let activity = ExpiringActivity("Send what was shared", backstop: Self.expiryWait + .milliseconds(500)) { [weak self] in
            Task { @MainActor in self?.cancelSending() }
            _ = await session.expire(within: ShareModel.expiryWait)
            // The lease went back with the session; a failed close leaves only SQLite's connection, which `close` retries.
            try? await store.close()
        }
        defer { activity.end() }
        // Signed out, moved or signed in again with other credentials while the lease was awaited: nothing connects, and
        // the rows wait for that account as the app's own queued messages do.
        guard await session.acquireLease(waitingUpTo: Self.leaseWait), !closing,
              (try? sources.authorization(root: root, accountID: accountID).get()) == account else {
            await session.end()
            return await session.states(ids)
        }
        let deadline = ContinuousClock.now + Self.sendBudget
        let task = Task { [weak self] in
            await session.send(messageIDs: ids, rooms: rooms, until: deadline) { states in
                await MainActor.run { self?.show(states, of: queued) }
            }
        }
        sessionTask = task
        let states = await task.value
        await session.end(presentation: presentation())
        return states
        #else
        // The Mac app keeps the lease while it runs and drains when rung; this only reads what it reports.
        guard let session = store.map({ ShareStateReader(store: $0, accountID: accountID) }) else { return [:] }
        let end = ContinuousClock.now + Self.macWatch
        var states = await session.states(ids)
        while states.values.contains(where: { $0 != .sent && !$0.isFailed }), ContinuousClock.now < end, !closing {
            show(states, of: queued)
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { break }
            states = await session.states(ids)
        }
        return states
        #endif
    }

    private func show(_ states: [String: ShareItemState], of queued: [String: [String]]) {
        for (chat, ids) in queued {
            deliveries[chat] = ShareRules.delivery(ids.map { states[$0] ?? .queued }, finished: false)
        }
    }

    // An unsaved item's data is gone with the sheet, so its chat's result says to share it again.
    private func settle(_ queued: [String: [String]], of recipients: [ShareRules.Chat], states: [String: ShareItemState], unsaved: Set<String>) {
        let saved = Dictionary(recipients.map { chat in (chat.id, (queued[chat.id] ?? []).map { states[$0] ?? .queued }) },
                               uniquingKeysWith: { first, _ in first })
        let signedOut = root.map { sources.authorization(root: $0, accountID: accountID) } == .failure(.signedOutSinceOpening)
        (deliveries, outcomeNote) = ShareRules.outcome(saved, unsaved: unsaved, signedOut: signedOut)
        phase = .finished
        for chat in recipients { failureReasons[chat.id] = ShareRules.reason(saved[chat.id] ?? [], isGroup: chat.isGroup) }
    }

    // Ends the connection and gives the lease back; the rows stay queued for the app.
    func cancelSending() {
        closing = true
        preparation.cancelAll()
        sessionTask?.cancel()
    }

    func close() async {
        cancelSending()
        await sendTask?.value
        await session?.end()
        if let donation { await Self.wait(for: donation, upTo: Self.donationWait) }
        try? await store?.close()
        store = nil
        SharedItemIntake.discardAll()
    }

    private func donate(to recipients: [ShareRules.Chat]) {
        guard let root, let store else { return }
        let account = accountID, groupRoot = root.deletingLastPathComponent(), load = sources.account
        // The donation reads each link again (`OutgoingDonation`).
        let suggestion = SuggestedConversation(accountID: account, names: names, links: contactLinks)
        let conversations = recipients.map { chat in
            suggestion.outgoing(chatID: chat.id, avatarHash: chat.avatarHash, roomMembers: chat.isGroup ? roomMembers[chat.id] ?? [] : nil)
        }
        donation = Task.detached {
            await OutgoingDonation.donate(conversations, store: store,
                                          avatar: { AvatarStore.suggestionImageData(root: root, account: account, hash: $0) },
                                          allowed: { await Self.mayDonate($0, store: store, groupRoot: groupRoot, load: load) })
        }
    }

    // Read afresh on each `OutgoingDonation.donate` call: no lease orders this against the app's deletions (the Mac's
    // sheet never takes it), so asking again keeps a donation from outliving one. A store this sheet already closed
    // reads as not allowed, which deletes rather than keeps.
    private nonisolated static func mayDonate(_ conversation: OutgoingConversation, store: MessageStore, groupRoot: URL,
                                              load: @Sendable () throws -> NotificationAccount?) async -> Bool {
        let account = conversation.accountID
        guard case .success = ShareAuthorization.check(groupRoot: groupRoot, accountID: account, load: load),
              OutgoingDonation.isAllowed(previews: (try? await store.notificationPreviewsEnabled(accountID: account)) == true,
                                         suggestions: ShareSuggestionSetting.isEnabled(accountID: account)) else { return false }
        return conversation.isGroup || !BlockedAddresses.load(accountID: account).blocks(conversation.chatID)
    }

    // Does not cancel `task`.
    private static func wait(for task: Task<Void, Never>, upTo limit: Duration) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await Task.sleep(for: limit) }
            await group.next()
            group.cancelAll()
        }
    }
}

extension ShareModel {
    #if os(iOS)
    // The server pushes nothing for a connected session, so what the share's connection receives alerts as the
    // notification extension would show it, bounded and for the signed-in account only.
    private func presentation() -> (@Sendable (MessageStore) async -> Void)? {
        guard let root, let account else { return nil }
        let accountID = accountID, blocklist = blocklist
        // Previews come from the store as the presenter plans; the suggestions setting is read as each request posts.
        let donates: @Sendable () -> Bool = { ShareSuggestionSetting.isEnabled(accountID: accountID) }
        return { store in
            let presenter = NotificationPresenter(posting: UserNotificationPoster(donates: donates, avatarData: { hash in
                AvatarStore.notificationImageData(root: root, account: accountID, hash: hash)
            }), addTimeout: .seconds(2), cleanupTimeout: .seconds(1), noticesReturns: true)
            let run = Task {
                try await presenter.present(store: store, accountID: accountID, progress: NotificationRunProgress(), blocklist: blocklist,
                                            authorize: { guard try NotificationAccount.load() == account else { throw CancellationError() } })
            }
            let watchdog = Task { try? await Task.sleep(for: .seconds(3)); run.cancel() }
            // An expiry cancels the teardown this runs in.
            _ = await withTaskCancellationHandler { await run.result } onCancel: { run.cancel() }
            watchdog.cancel()
        }
    }

    private static func backgroundAccount(_ account: NotificationAccount) -> BackgroundAccount {
        BackgroundAccount(route: account.route, domain: account.domain, username: account.username, password: account.password,
                          pin: account.pin, sasl2: account.backgroundSASL2, resource: SharedSession.resource(accountID: account.accountID),
                          push: PushRegistrationState.sessionSubscription(saved: account.push,
                                                                          state: try? PushRegistrationState.load(accountID: account.accountID)),
                          leftForeground: SharedSession.leftForeground(), streamProfiles: SharedSession.streamProfiles,
                          rejectedPasswords: SharedSession.rejectedPasswords)
    }
    #endif

    // The host leaving, or the sheet swiped away, ends sending and then closes SQLite under the extension's own
    // background time, so the process is never suspended holding a lock on the App Group database (0xdead10cc).
    func suspend() async {
        away = true
        cancelSending()
        #if os(iOS)
        let store = store, session = session
        let activity = ExpiringActivity("Close storage before suspension", backstop: Self.expiryWait + .milliseconds(500)) {
            _ = await session?.expire(within: ShareModel.expiryWait)
            if let store { await Self.park(store) }
        }
        defer { activity.end() }
        #endif
        await sendTask?.value
        await session?.end()
        if let donation { await Self.wait(for: donation, upTo: Self.donationWait) }
        guard away, let store else { return }
        await Self.park(store)
        if !away { MessageStore.reopeningAllowed = true }
    }

    // The host is back: the next call reopens the store.
    func resume() {
        away = false
        MessageStore.reopeningAllowed = true
    }

    // Nothing in this process reopens it until `resume`. A store that refuses closes for good, lease and SQLite both.
    private nonisolated static func park(_ store: MessageStore) async {
        MessageStore.reopeningAllowed = false
        do { try await store.park() } catch {
            // Its connection, if that close fails too, closes in its deinit; nothing is left to report the failure to.
            try? await store.close()
        }
    }
}
