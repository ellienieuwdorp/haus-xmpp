import AVFoundation
import Foundation
import ImageIO
import MessageStore
import MessagingCore
import OMEMO
import Photos
import PhotosUI
import SwiftUI
#if os(iOS)
import UIKit
#endif
import UniformTypeIdentifiers
import XMPPProtocol

extension MediaSourceStore {
    // A picker item's original as a file of the tray's own: a movie as a file, so a large clip never sits in memory twice.
    func keep(photo item: PhotosPickerItem) async throws -> MediaSource {
        if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
            guard let movie = try await item.loadTransferable(type: PickedMovie.self) else { throw AttachmentPreparer.Failure.unreadable }
            do {
                return try adopt(movie.url, kind: .video, name: "video")
            } catch {
                // The copy is in the temporary folder, which the system empties anyway.
                try? FileManager.default.removeItem(at: movie.url)
                throw error
            }
        }
        guard let data = try await item.loadTransferable(type: Data.self) else { throw AttachmentPreparer.Failure.unreadable }
        let type = item.supportedContentTypes.first { $0.conforms(to: .image) }
        return try keep(data, kind: .image, name: "photo", fileExtension: type?.preferredFilenameExtension ?? "jpg")
    }

    #if os(iOS)
    // Taken at once, so a capture the tray never accepts is deleted with its source.
    func keep(capture: CameraCapture) throws -> MediaSource {
        switch capture {
        case .image(let data): try keep(data, kind: .image, name: "photo", fileExtension: "jpg")
        case .movie(let url): try adopt(url, kind: .video, name: "video")
        }
    }
    #endif
}

extension PickedOriginal {
    // A photo or video file keeps a copy as its original; anything else prepares straight from where it is.
    static func job(file url: URL, limit: Int, store: MediaSourceStore) -> @Sendable (_ keepingFirst: Int?) async throws -> PickedMedia {
        let type = UTType(filenameExtension: url.pathExtension)
        guard let kind = MediaSource.kind(of: type) else {
            return { first in
                PickedMedia(try await AttachmentPreparer.prepare(fileURL: url, name: url.lastPathComponent, type: type, limit: limit, keepingFirst: first))
            }
        }
        let original = PickedOriginal { try store.keep(copyOf: url, kind: kind, name: url.lastPathComponent) }
        return { first in try await original.prepare(keepingFirst: first, limit: limit) }
    }
}

// A file, so a large clip never sits in memory twice.
private struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let name = UUID().uuidString + "." + (received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension)
            let copy = FileManager.default.temporaryDirectory.appending(path: name)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}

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

    // Suspended until resumed, so the row names the attempt before any completion can arrive.
    func prepare(file: URL, slot: XMPPUploadSlot, size: Int, contentType: String, tag: UploadTag) -> URLSessionUploadTask {
        var request = URLRequest(url: slot.put)
        request.httpMethod = "PUT"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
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

// `lock` serialises the two handlers; the journal locks itself.
private final class UploadSessionEvents: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let journal: UploadJournal
    private let lock = NSLock()
    private var finished: @Sendable () -> Void = {}
    private var delivered: (@MainActor @Sendable () -> Void)?

    init(journal: UploadJournal) { self.journal = journal }

    func onFinish(_ handler: @escaping @Sendable () -> Void) { lock.withLock { finished = handler } }
    func awaitDelivery(_ completion: @escaping @MainActor @Sendable () -> Void) { lock.withLock { delivered = completion } }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let tag = UploadTag(taskDescription: task.taskDescription) else { return }
        journal.record(UploadOutcome(tag: tag, succeeded: Self.succeeded(task, error: error), tooLarge: Self.tooLarge(task), finishedAt: Date()))
        lock.withLock { finished }()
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
