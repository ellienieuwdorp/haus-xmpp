import Foundation
import MessageStore
import MessagingCore
import OMEMO
import XMPPProtocol

// A file that uses up its tries is failed, so a server that keeps refusing it cannot hold back later messages in its
// chat. Counts live in memory: each launch gives a stuck file fresh tries.
struct UploadFailureBudget {
    static let limit = 3
    // Lets a pass that runs meanwhile skip the file instead of using its tries up.
    static let backOff: Duration = .seconds(5)
    private var failures: [String: Int] = [:]
    private var waitUntil: [String: ContinuousClock.Instant] = [:]

    mutating func recordFailure(_ messageID: String, at now: ContinuousClock.Instant = .now) -> Bool {
        let count = failures[messageID, default: 0] + 1
        failures[messageID] = count < Self.limit ? count : nil
        waitUntil[messageID] = count < Self.limit ? now + Self.backOff : nil
        return count >= Self.limit
    }

    func isWaiting(_ messageID: String, at now: ContinuousClock.Instant = .now) -> Bool {
        waitUntil[messageID].map { now < $0 } ?? false
    }

    mutating func reset(_ messageID: String) { failures[messageID] = nil; waitUntil[messageID] = nil }
}

// A request made while a pass runs starts another pass when it ends, so work queued meanwhile is not left waiting.
@MainActor final class RerunningPass {
    private var requested = false
    private var running = false
    private let makePass: @MainActor () -> (@MainActor () async -> Void)?

    init(_ makePass: @escaping @MainActor () -> (@MainActor () async -> Void)?) { self.makePass = makePass }

    func request() {
        requested = true
        guard !running, let pass = makePass() else { return }
        requested = false
        running = true
        Task { [weak self] in
            await pass()
            guard let self else { return }
            self.running = false
            if self.requested { self.request() }
        }
    }
}

// The system finishes PUTs for a suspended or exited app. One per session identifier, made at launch (and on a
// relaunch for session events) so the system can deliver what finished while the app was away; each completion is
// journaled before the delegate returns and matched to its row by tag.
final class AttachmentUploader: UploadTasks, Sendable {
    static let identifierPrefix = "haus.xmpp.ios.uploads."
    private static let registry = Registry()

    let journal: UploadJournal
    private let events: UploadSessionEvents
    private let session: URLSession

    static func shared(scope: String) -> AttachmentUploader { registry.uploader(scope: scope) }

    // The app delegate's session-events callback. False for a session this app does not own.
    static func handleEvents(forSession identifier: String, completion: @escaping @MainActor @Sendable () -> Void) -> Bool {
        guard identifier.hasPrefix(identifierPrefix) else { return false }
        shared(scope: String(identifier.dropFirst(identifierPrefix.count))).events.awaitDelivery(completion)
        return true
    }

    private init(scope: String) {
        journal = UploadJournal(file: UploadJournal.file(scope: scope))
        events = UploadSessionEvents(journal: journal)
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifierPrefix + scope)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        session = URLSession(configuration: configuration, delegate: events, delegateQueue: nil)
    }

    // Called off the main thread after each completion is journaled.
    func onFinish(_ handler: @escaping @Sendable () -> Void) { events.onFinish(handler) }

    // Called off the main thread as bytes go out and once each attempt ends; none while the app is suspended.
    func onProgress(_ handler: @escaping @Sendable (UploadEvent) -> Void) { events.onProgress(handler) }

    func progress() async -> [UploadEvent] {
        await session.allTasks.compactMap { task in
            guard task.state == .running, let tag = UploadTag(taskDescription: task.taskDescription) else { return nil }
            return UploadSessionEvents.sent(tag, sent: task.countOfBytesSent, of: task.countOfBytesExpectedToSend)
        }
    }

    // Suspended until resumed, so the row names the attempt before any completion can arrive.
    func prepare(file: URL, slot: XMPPUploadSlot, size: Int, tag: UploadTag) -> URLSessionUploadTask {
        var request = URLRequest(url: slot.put)
        request.httpMethod = "PUT"
        request.setValue(XMPPUploadSlot.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(String(size), forHTTPHeaderField: "Content-Length")
        for (name, value) in slot.headers { request.setValue(value, forHTTPHeaderField: name) }
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = tag.taskDescription
        return task
    }

    func states() async -> [UploadTaskState] {
        await session.allTasks.compactMap { task in
            let phase: UploadTaskState.Phase
            switch task.state {
            case .running, .suspended: phase = .live
            case .completed: phase = .finished(succeeded: UploadSessionEvents.succeeded(task, error: task.error), tooLarge: UploadSessionEvents.tooLarge(task))
            case .canceling: return nil
            @unknown default: return nil
            }
            return UploadTaskState(taskID: task.taskIdentifier, tag: UploadTag(taskDescription: task.taskDescription), phase: phase)
        }
    }

    func apply(resume: Set<Int>, cancel: Set<Int>) async {
        guard !resume.isEmpty || !cancel.isEmpty else { return }
        for task in await session.allTasks {
            if cancel.contains(task.taskIdentifier) { task.cancel() } else if resume.contains(task.taskIdentifier) { task.resume() }
        }
    }

    // `lock` serialises `uploaders`.
    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var uploaders: [String: AttachmentUploader] = [:]

        func uploader(scope: String) -> AttachmentUploader {
            lock.withLock {
                if let uploader = uploaders[scope] { return uploader }
                let uploader = AttachmentUploader(scope: scope)
                uploaders[scope] = uploader
                return uploader
            }
        }
    }
}

// `lock` serialises the handlers; the journal locks itself.
private final class UploadSessionEvents: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let journal: UploadJournal
    private let lock = NSLock()
    private var finished: @Sendable () -> Void = {}
    private var progressed: @Sendable (UploadEvent) -> Void = { _ in }
    private var delivered: (@MainActor @Sendable () -> Void)?

    init(journal: UploadJournal) { self.journal = journal }

    func onFinish(_ handler: @escaping @Sendable () -> Void) { lock.withLock { finished = handler } }
    func onProgress(_ handler: @escaping @Sendable (UploadEvent) -> Void) { lock.withLock { progressed = handler } }
    func awaitDelivery(_ completion: @escaping @MainActor @Sendable () -> Void) { lock.withLock { delivered = completion } }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard let tag = UploadTag(taskDescription: task.taskDescription),
              let event = Self.sent(tag, sent: totalBytesSent, of: totalBytesExpectedToSend) else { return }
        lock.withLock { progressed }(event)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let tag = UploadTag(taskDescription: task.taskDescription) else { return }
        journal.record(UploadOutcome(tag: tag, succeeded: Self.succeeded(task, error: error), tooLarge: Self.tooLarge(task), finishedAt: Date()))
        let (finished, progressed) = lock.withLock { (finished, progressed) }
        progressed(.ended(tag))
        finished()
    }

    static func sent(_ tag: UploadTag, sent: Int64, of expected: Int64) -> UploadEvent? {
        expected > 0 ? .sent(tag, fraction: Double(sent) / Double(expected)) : nil
    }

    // Every completion of a relaunch was delivered, and journaled, before this.
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let completion = lock.withLock {
            defer { delivered = nil }
            return delivered
        }
        guard let completion else { return }
        Task { @MainActor in completion() }
    }

    static func succeeded(_ task: URLSessionTask, error: (any Error)?) -> Bool {
        error == nil && (200...299).contains((task.response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    // A proxy in front of the upload service may cap bodies below the advertised `max-file-size`.
    static func tooLarge(_ task: URLSessionTask) -> Bool { (task.response as? HTTPURLResponse)?.statusCode == 413 }
}

extension AppModel {
    func startUploads() { uploadPasses.request() }

    func uploadPass() -> (@MainActor () async -> Void)? {
        guard session.isReady, hasTransportOwnership, transportWanted && !quiescing || engine.backgroundPhase == .grace,
              let client, let store, let uploader, let service = uploadService, let files else { return nil }
        let account = accountID, token = generation
        return { [weak self] in
            guard let pending = try? await store.attachmentsAwaitingUpload(accountID: account) else { return }
            for message in pending where message.attachment?.uploadTaskID == nil {
                guard let attachment = message.attachment, self?.generation == token else { return }
                if self?.uploadHolds.isWaiting(message.id) == true { continue }
                let staged = files.stagingURL(messageID: message.id)
                guard let size = try? FileManager.default.attributesOfItem(atPath: staged.path)[.size] as? Int else {
                    // The staged ciphertext is gone (a cleared cache); the message can never be sent as is.
                    try? await store.failQueuedOutgoing(accountID: account, messageID: message.id)
                    continue
                }
                do {
                    let slot = try await client.requestUploadSlot(service: service, fileExtension: attachment.uploadExtension, size: size)
                    let tag = UploadTag(account: account, messageID: message.id, url: slot.get.absoluteString)
                    let task = uploader.prepare(file: staged, slot: slot, size: size, tag: tag)
                    do { try await store.setAttachmentUploadTask(accountID: account, messageID: message.id, taskID: task.taskIdentifier, url: tag.url) } catch {
                        task.cancel()
                        throw error
                    }
                    task.resume()
                    self?.uploadProgress.apply(.sent(tag, fraction: 0))
                    if self?.accountID == account, let host = slot.get.host()?.lowercased() { self?.noteLinkPreviewHosts([host]) }
                } catch {
                    // A dropped connection is not the server refusing; the reconnect starts uploads again.
                    let dropped = error is CancellationError || [XMPPClientError.notConnected, .connectionClosed].contains { $0 == error as? XMPPClientError }
                    guard let self, self.generation == token, !dropped else { continue }
                    await self.uploadRefused(message, by: UploadRefusal(error, now: .now), service: service, account: account, token: token)
                }
            }
        }
    }

    nonisolated static var uploadScope: String { launchTestSessionID ?? "primary" }

    // The upload session reports in the background too; its outcomes are settled under background time, so parked
    // storage reopens for them and parks again.
    func uploadFinished() async {
        await BackgroundActivity.during("Record a finished upload") { await reconcileUploads(stranding: false) }
    }

    // Adopts what the session runs or finished while the app was away. Only a reconcile, once the session delivered
    // that, gives a slot with neither a new one.
    func reconcileUploads(stranding: Bool = true) async {
        guard let store, let uploader, let files, !accountID.isEmpty else { return }
        let account = accountID
        let settler = UploadSettler(store: store, tasks: uploader, journal: uploader.journal)
        let settled = await settler.settle(account: account, detectsStranded: stranding, now: Date())
        guard accountID == account else { return }
        for event in await uploader.progress() { uploadProgress.apply(event) }
        guard accountID == account else { return }
        for id in settled.uploaded {
            uploadHolds.reset(id)
            // A staged file left behind goes with the cache; the upload is recorded either way.
            try? FileManager.default.removeItem(at: files.stagingURL(messageID: id))
        }
        for message in settled.failed { await uploadFailed(message, account: account, reason: settled.reason(for: message)) }
        if !settled.uploaded.isEmpty, accountID == account { await refresh(); startOutbox() }
        // A grace held for uploads ends once none is left.
        await graceUploadsChanged()
        guard stranding, accountID == account else { return }
        let stranded = ((try? await store.attachmentsAwaitingUpload(accountID: account)) ?? []).filter { $0.attachment?.uploadTaskID == nil }
        guard accountID == account else { return }
        if uploadService == nil, !stranded.isEmpty {
            // The server no longer offers uploads, so these files would hold their chats forever.
            for message in stranded { try? await store.failQueuedOutgoing(accountID: account, messageID: message.id) }
            error = "This server no longer accepts files, so \(stranded.count == 1 ? "a file was" : "\(stranded.count) files were") not sent."
            await refresh()
            startOutbox()
            return
        }
        startUploads()
    }
}
