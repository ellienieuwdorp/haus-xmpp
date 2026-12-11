import Foundation
import MessageStore
import MessagingCore
import os
import XMPPProtocol
#if os(macOS)
import AppKit
#endif

// What is shared is prepared whole before anything is queued, so a refused file leaves nothing half sent and Send can be
// pressed again.
extension ShareModel {
    struct Outgoing {
        let id: UUID
        let prepare: @MainActor () async throws -> PreparedAttachment
    }

    enum Refusal: Equatable, Sendable { case tooLong(item: UUID, seconds: Int), refused(String), cancelled }

    // Also bounds how long the iPhone stays connected once it has the lease.
    static let leaseWait: Duration = .seconds(3)
    static let sendBudget: Duration = .seconds(25)
    // Bounds how long closing waits for donations before the store closes under them (`mayDonate`).
    static let donationWait: Duration = .seconds(2)
    // How long an expiring activity waits for the lease release. The socket is closed first, so what is left is
    // joining tasks and SQLite work, which takes milliseconds; the rest is margin for a slow device.
    nonisolated static let expiryWait: Duration = .milliseconds(1500)

    // The files as they came; the iPhone's media approval hands over edited ones instead.
    func send() {
        guard canSend else { return }
        let limit = attachmentLimit
        let outgoing = files.compactMap { item in
            item.file.map { file in
                let first = shortened[item.id]
                return Outgoing(id: item.id) {
                    try await AttachmentPreparer.prepare(fileURL: file, name: item.name, type: item.type, limit: limit, keepingFirst: first)
                }
            }
        }
        let sending = submit(outgoing, text: text)
        Task {
            switch await sending.value {
            case .tooLong(let item, let seconds)?:
                offered = item
                offer = .init(seconds: seconds)
            case .refused(let reason)?: notice = reason
            case .cancelled?, nil: break
            }
        }
    }

    func answer(_ shortening: AttachmentPreparer.Shortening, accepted: Bool) {
        guard offer?.id == shortening.id, let item = offered else { return }
        offer = nil
        guard accepted else { return }
        shortened[item] = shortening.seconds
        send()
    }

    // Nil once everything is queued and its sending ended. After a refusal nothing was queued.
    func submit(_ files: [Outgoing], text: String) -> Task<Refusal?, Never> {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard phase == .ready, !selection.isEmpty, authorize() else { return Task { .cancelled } }
        guard body.utf8.count <= OutgoingEnqueue.maximumTextBytes else { return Task { .refused("This message is too long to send.") } }
        phase = .sending
        progress = 0
        isPreparing = !files.isEmpty
        let task = Task { await run(files, body: body, to: selectedChats) }
        sendTask = task
        return task
    }

    private func run(_ files: [Outgoing], body: String, to recipients: [ShareRules.Chat]) async -> Refusal? {
        let messages = (files.count + (body.isEmpty ? 0 : 1)) * recipients.count
        let prepared: [PreparedAttachment]
        do { prepared = try await prepare(files, messages: messages) } catch {
            isPreparing = false
            phase = .ready
            return Self.refusal(error)
        }
        isPreparing = false
        for chat in recipients { deliveries[chat.id] = .sending }
        let (queued, uploads, failed) = await enqueue(prepared, body: body, to: recipients)
        if queued.isEmpty, !authorize() { return .cancelled }
        guard !queued.isEmpty else {
            await settle(queued, of: recipients, states: [:], unsaved: failed)
            return nil
        }
        donate(to: recipients.filter { queued[$0.id] != nil })
        OutboxRing.ring()
        let states = await deliver(queued, rooms: Set(recipients.filter(\.isGroup).map(\.id)),
                                   uploading: { [weak self] in self?.showUpload($0, of: uploads) }) { [weak self] states in
            self?.show(states, of: queued, prepared: files.count, messages: messages)
        }
        endUpload()
        await settle(queued, of: recipients, states: states, unsaved: failed)
        return nil
    }

    private struct Refused: Error { let item: UUID, reason: any Error }

    // One at a time, so only one original is decoded.
    private func prepare(_ files: [Outgoing], messages: Int) async throws -> [PreparedAttachment] {
        guard !files.isEmpty else { return [] }
        let feed = watchPreparation(of: files.map(\.id))
        let work = Task {
            var ready: [PreparedAttachment] = []
            for file in files {
                try Task.checkCancellation()
                do {
                    ready.append(try await AttachmentStage.$reporter.withValue(feed.reporter) {
                        try await AttachmentStage.$item.withValue(file.id) { try await file.prepare() }
                    })
                } catch { throw Refused(item: file.id, reason: error) }
                progress = ShareRules.progress(prepared: ready.count, of: files.count, sent: 0, of: messages)
            }
            try Task.checkCancellation()
            return ready
        }
        preparation = work
        defer {
            preparation = nil
            endPreparation(feed)
        }
        return try await work.value
    }

    private static func refusal(_ error: any Error) -> Refusal {
        guard let refused = error as? Refused, !(refused.reason is CancellationError) else { return .cancelled }
        if case AttachmentPreparer.Failure.tooLong(let seconds) = refused.reason { return .tooLong(item: refused.item, seconds: seconds) }
        return .refused((refused.reason as? any LocalizedError)?.errorDescription ?? "This file could not be read.")
    }

    // Nothing is queued yet, so the approval comes back as it was.
    func stopPreparing() { preparation?.cancel() }

    // The messages queued for each chat, the file messages in the order they upload, and the chats something could not
    // be saved for.
    private func enqueue(_ files: [PreparedAttachment], body: String,
                         to recipients: [ShareRules.Chat]) async -> (queued: [String: [String]], uploads: [String], failed: Set<String>) {
        var queued: [String: [String]] = [:]
        var uploads: [String] = []
        var failed: Set<String> = []
        guard let store, let encryption, let root else { return (queued, uploads, Set(recipients.map(\.id))) }
        let account = accountID, limit = attachmentLimit, sources = sources
        // The app may sign the account out between two messages.
        let authorize: @Sendable () throws -> Void = { _ = try sources.authorization(root: root, accountID: account).get() }
        let attachmentFiles = AttachmentFiles(directory: root, account: account)
        func save(file: Bool = false, _ enqueue: (_ chatID: String) async throws -> StoredMessage) async {
            for chat in recipients {
                do {
                    let id = try await enqueue(chat.id).id
                    queued[chat.id, default: []].append(id)
                    if file { uploads.append(id) }
                } catch { failed.insert(chat.id) }
            }
        }
        for file in files {
            await save(file: true) {
                try await OutgoingEnqueue.file(file, account: account, chatID: $0, limit: limit, store: store, files: attachmentFiles,
                                               encryption: encryption, authorize: authorize)
            }
        }
        if !body.isEmpty {
            await save { try await OutgoingEnqueue.text(body, account: account, chatID: $0, store: store, authorize: authorize) }
        }
        for chat in recipients where queued[chat.id] == nil { deliveries[chat.id] = .failed }
        return (queued, uploads, failed)
    }

    // The rows are already durable, so a lease held elsewhere, a lost connection or a dismissed sheet leaves them for
    // the app's next connection.
    private func deliver(_ queued: [String: [String]], rooms: Set<String>, uploading: @escaping @MainActor (ShareUploadProgress) -> Void,
                         show: @escaping @MainActor ([String: ShareItemState]) -> Void) async -> [String: ShareItemState] {
        let ids = queued.values.flatMap { $0 }
        #if os(iOS)
        guard let store, let encryption, let root, let account else { return [:] }
        let session = ShareSession(store: store, encryption: encryption, files: AttachmentFiles(directory: root, account: accountID),
                                   account: Self.backgroundAccount(account), uploadService: uploadService)
        self.session = session
        #if DEBUG
        // `-haus-share-queue-only` on the app's last launch: lab runs check that a share queued here sends from the app.
        if SharedSession.groupDefaults?.bool(forKey: ShareModel.queueOnlyKey) == true {
            return await ShareStateReader(store: store, accountID: accountID).states(ids)
        }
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
        // In order, so a file's end is never overtaken by its last bytes.
        let (reports, sink) = AsyncStream.makeStream(of: ShareUploadProgress.self)
        let reading = Task { for await report in reports { uploading(report) } }
        let task = Task {
            await session.send(messageIDs: ids, rooms: rooms, until: deadline, uploading: { sink.yield($0) }) { states in
                await show(states)
            }
        }
        sessionTask = task
        let states = await task.value
        sink.finish()
        await reading.value
        await session.end(presentation: presentation())
        return states
        #else
        // The Mac app keeps the lease while it runs and drains when rung; this only reads what it reports.
        guard let session = store.map({ ShareStateReader(store: $0, accountID: accountID) }) else { return [:] }
        let end = ContinuousClock.now + (Self.isAppRunning ? Self.sendBudget : .zero)
        let beacons = UploadBeacon.Reader(), meter = ShareUploadMeter()
        defer { beacons.stop() }
        var states = await session.states(ids)
        while states.values.contains(where: { $0 != .sent && !$0.isFailed }), ContinuousClock.now < end, !closing {
            show(states)
            for id in ids {
                if let report = beacons.read(account: accountID, messageID: id).flatMap(meter.pass) { uploading(report) }
            }
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { break }
            states = await session.states(ids)
        }
        return states
        #endif
    }

    // Which of the share's files is uploading, such as "2 of 3"; an end clears only the file it is for.
    func showUpload(_ report: ShareUploadProgress, of files: [String]) {
        guard report.accountID == accountID, let index = files.firstIndex(of: report.messageID) else { return }
        guard let fraction = report.fraction else {
            if uploadingID == report.messageID { endUpload() }
            return
        }
        uploadingID = report.messageID
        uploading = AttachmentStage(.uploading, fraction: fraction)
        uploadPosition = files.count > 1 ? "\(index + 1) of \(files.count)" : nil
    }

    func endUpload() { (uploading, uploadPosition, uploadingID) = (nil, nil, nil) }

    #if os(macOS)
    private static var isAppRunning: Bool {
        let own = Bundle.main.bundleIdentifier ?? ""
        let app = own.hasSuffix(".share") ? String(own.dropLast(".share".count)) : own
        return !NSRunningApplication.runningApplications(withBundleIdentifier: app).isEmpty
    }
    #endif

    private func show(_ states: [String: ShareItemState], of queued: [String: [String]], prepared: Int, messages: Int) {
        for (chat, ids) in queued {
            deliveries[chat] = ShareRules.delivery(ids.map { states[$0] ?? .queued }, finished: false)
        }
        progress = ShareRules.progress(prepared: prepared, of: prepared, sent: states.values.count { $0 == .sent }, of: messages)
    }

    // An unsaved item's data is gone with the sheet, so its chat's result says to share it again.
    private func settle(_ queued: [String: [String]], of recipients: [ShareRules.Chat], states: [String: ShareItemState], unsaved: Set<String>) async {
        let saved = Dictionary(recipients.map { chat in (chat.id, (queued[chat.id] ?? []).map { states[$0] ?? .queued }) },
                               uniquingKeysWith: { first, _ in first })
        let signedOut = root.map { sources.authorization(root: $0, accountID: accountID) } == .failure(.signedOutSinceOpening)
        let outcome = ShareRules.outcome(saved, unsaved: unsaved, signedOut: signedOut)
        // A device may have turned up only while sending.
        for chat in recipients {
            let holds = outcome.deliveries[chat.id] == .queued && !closing
            failureReasons[chat.id] = if holds, await encryptionState(of: chat) == .needsReview { "A device needs your review" }
                else { ShareRules.reason(saved[chat.id] ?? [], isGroup: chat.isGroup) }
        }
        (deliveries, outcomeNote) = outcome
        phase = .finished
    }

    // The sheet closes by itself only when the server has everything.
    var isSent: Bool { phase == .finished && !deliveries.isEmpty && deliveries.values.allSatisfy { $0 == .sent } }

    var isSubmitted: Bool { phase == .finished || phase == .sending && !isPreparing }

    // Ends the connection and gives the lease back; the rows stay queued for the app.
    func cancelSending() {
        closing = true
        sessionTask?.cancel()
    }

    func close() async {
        closed = true
        stopPreparing()
        cancelSending()
        _ = await sendTask?.value
        await session?.end()
        if let donation { await Self.wait(for: donation, upTo: Self.donationWait) }
        do { try await store?.close() } catch { Self.log.error("share could not close storage: \(error, privacy: .private)") }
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

    private static func wait(for task: Task<Void, Never>, upTo limit: Duration) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await task.value }
            group.addTask { do { try await Task.sleep(for: limit) } catch { return } }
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
            let watchdog = Task {
                try await Task.sleep(for: .seconds(3))
                run.cancel()
            }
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
        let activity = ExpiringActivity("Close storage before suspension", backstop: Self.expiryWait + .milliseconds(500)) { [weak self] in
            Task { @MainActor in self?.stopPreparing() }
            _ = await session?.expire(within: ShareModel.expiryWait)
            if let store { await Self.park(store) }
        }
        defer { activity.end() }
        #endif
        _ = await sendTask?.value
        await session?.end()
        if let donation { await Self.wait(for: donation, upTo: Self.donationWait) }
        guard away, let store else { return }
        await Self.park(store)
        if !away { MessageStore.reopeningAllowed = true }
    }

    func resume() {
        away = false
        closing = closed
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
