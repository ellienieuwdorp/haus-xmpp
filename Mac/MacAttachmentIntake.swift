import AppKit
import MessagingCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// What a tray item keeps to be edited again. The file it had before any edit stays, so Revert needs no new encode.
struct EditableMedia {
    let source: MediaSource
    let baseline: MediaEdit?
    var edit: MediaEdit?
    let original: PreparedAttachment
    let originalPreview: PlatformImage?

    init?(_ picked: PickedMedia, preview: PlatformImage?) {
        guard let source = picked.source else { return nil }
        self.source = source
        baseline = picked.edit
        edit = picked.edit
        original = picked.prepared
        originalPreview = preview
    }

    var isEdited: Bool { edit != baseline }
}

struct MacTrayItem: Identifiable {
    let id = UUID()
    let label: String
    var prepared: PreparedAttachment?
    var preview: NSImage?
    // Nil for a file that is neither a photo nor a video.
    var editable: EditableMedia?
    // Prepared again after an edit; Send waits for it.
    var reworking = false
    // How far its preparation is, from when it is queued until it is done.
    var stage: AttachmentStageFeed?

    var isEdited: Bool { editable?.isEdited ?? false }
    var canEdit: Bool { editable != nil && prepared != nil && !reworking }

    // The originals of items that left the tray go now rather than whenever their last holder lets go.
    static func discardSources(of old: [MacTrayItem], keeping new: [MacTrayItem]) {
        let kept = Set(new.compactMap { $0.editable.map { ObjectIdentifier($0.source) } })
        for item in old {
            guard let source = item.editable?.source, !kept.contains(ObjectIdentifier(source)) else { continue }
            source.discard()
        }
    }
}

// Each file holds its place in the tray from the start and is reduced in the order it came, so a slow video cannot
// let a later photo jump ahead; one too large or unreadable shows why and the rest still land. A video too long to
// send whole keeps its place while the dialog offers its start. An edit goes through the same queue, in its place.
@MainActor enum MacAttachmentIntake {
    struct Job {
        let label: String
        let prepare: (_ keepingFirst: Int?) async throws -> PickedMedia
    }

    struct Offer {
        let item: UUID
        let shortening: AttachmentPreparer.Shortening
        let job: Job
    }

    static func jobs(for attachments: MacComposerAttachments, limit: Int, store: MediaSourceStore = .shared) -> [Job] {
        switch attachments {
        case .files(let urls):
            urls.map { url in Job(label: url.lastPathComponent, prepare: PickedOriginal.job(file: url, limit: limit, store: store)) }
        case .image(let data, let type):
            [Job(label: "Photo") { first in
                let original = PickedOriginal(try store.keep(data, kind: .image, name: "photo", fileExtension: type.preferredFilenameExtension ?? "jpg"))
                return try await original.prepare(keepingFirst: first, limit: limit)
            }]
        case .pdf(let data):
            [Job(label: "Document") { _ in
                guard data.count <= limit else { throw AttachmentPreparer.Failure.tooLarge(limit: limit) }
                return PickedMedia(PreparedAttachment(data: data, name: "Scan.pdf", mediaType: "application/pdf", width: nil, height: nil))
            }]
        }
    }

    static func jobs(forPhotos items: [PhotosPickerItem], limit: Int, store: MediaSourceStore = .shared) -> [Job] {
        items.map { item in
            let original = PickedOriginal { try await store.keep(photo: item) }
            return Job(label: item.supportedContentTypes.contains { $0.conforms(to: .movie) } ? "Video" : "Photo") { first in
                try await original.prepare(keepingFirst: first, limit: limit)
            }
        }
    }

    static func add(_ jobs: [Job], to state: MacComposerState, model: AppModel) {
        guard !jobs.isEmpty else { return }
        let room = ComposerPlan.trayLimit - state.tray.count
        if jobs.count > room { model.error = "You can attach up to \(ComposerPlan.trayLimit) files at a time." }
        let accepted = Array(jobs.prefix(max(0, room)))
        guard !accepted.isEmpty else { return }
        let items = accepted.map { MacTrayItem(label: $0.label) }
        state.tray.append(contentsOf: items)
        for (item, job) in zip(items, accepted) { prepare(item.id, job, keepingFirst: nil, in: state, model: model) }
    }

    static func remove(_ id: UUID, from state: MacComposerState) {
        state.preparation.cancel(id)
        state.tray.removeAll { $0.id == id }
        state.offers.removeAll { $0.item == id }
    }

    static func answer(_ shortening: AttachmentPreparer.Shortening, accepted: Bool, state: MacComposerState, model: AppModel) {
        guard let index = state.offers.firstIndex(where: { $0.shortening.id == shortening.id }) else { return }
        let offer = state.offers.remove(at: index)
        if accepted {
            // An edit that was too long keeps showing its last file while the start prepares.
            if let index = state.tray.firstIndex(where: { $0.id == offer.item }), state.tray[index].prepared != nil { state.tray[index].reworking = true }
            prepare(offer.item, offer.job, keepingFirst: shortening.seconds, in: state, model: model)
        } else if state.tray.first(where: { $0.id == offer.item })?.prepared == nil {
            remove(offer.item, from: state)
        }
    }

    // Prepares the item again from its original with `edit` (nil for the whole original). The edit it first came with
    // needs no new encode.
    static func edit(_ id: UUID, to edit: MediaEdit?, in state: MacComposerState, model: AppModel) {
        guard let index = state.tray.firstIndex(where: { $0.id == id }), let editable = state.tray[index].editable, !state.tray[index].reworking else { return }
        guard edit != editable.baseline else { return revert(id, in: state) }
        guard edit != editable.edit else { return }
        let source = editable.source, limit = model.attachmentLimit
        state.tray[index].reworking = true
        prepare(id, Job(label: state.tray[index].label) { first in
            let trimmed = first.map { seconds in MediaEdit.video((edit?.trim ?? .first(seconds)).keepingFirst(seconds)) } ?? edit
            return PickedMedia(try await AttachmentPreparer.prepare(source, edit: trimmed, limit: limit), source: source, edit: trimmed)
        }, keepingFirst: nil, in: state, model: model)
    }

    static func revert(_ id: UUID, in state: MacComposerState) {
        guard let index = state.tray.firstIndex(where: { $0.id == id }), let editable = state.tray[index].editable, !state.tray[index].reworking else { return }
        state.tray[index].prepared = editable.original
        state.tray[index].preview = editable.originalPreview
        state.tray[index].editable?.edit = editable.baseline
    }

    private static func prepare(_ item: UUID, _ job: Job, keepingFirst first: Int?, in state: MacComposerState, model: AppModel) {
        let account = model.accountID
        let outcome = Outcome()
        // Nothing shown until the queue reaches it: the card says it waits.
        let feed = AttachmentStageFeed()
        if let index = state.tray.firstIndex(where: { $0.id == item }) { state.tray[index].stage = feed }
        state.preparation.enqueue(item, {
            try await AttachmentStage.$reporter.withValue(feed.reporter) {
                AttachmentStage.checking()
                let picked = try await job.prepare(first)
                outcome.picked = picked
                return picked.prepared
            }
        }, done: { result in
            feed.stop()
            guard let index = state.tray.firstIndex(where: { $0.id == item }) else { return }
            if state.tray[index].stage === feed { state.tray[index].stage = nil }
            let reworked = state.tray[index].editable != nil
            switch result {
            case .success(let prepared):
                let preview = await AttachmentThumbnails.preview(of: prepared)
                guard model.accountID == account, let index = state.tray.firstIndex(where: { $0.id == item }), let picked = outcome.picked else { return }
                state.tray[index].prepared = prepared
                state.tray[index].preview = preview
                state.tray[index].reworking = false
                if reworked { state.tray[index].editable?.edit = picked.edit } else { state.tray[index].editable = EditableMedia(picked, preview: preview) }
            case .failure(AttachmentPreparer.Failure.tooLong(let seconds)) where model.accountID == account:
                state.tray[index].reworking = false
                state.offers.append(Offer(item: item, shortening: .init(seconds: seconds), job: job))
            case .failure(let error):
                // An edit that fails leaves the item as it was; a first preparation that fails leaves the tray.
                if reworked { state.tray[index].reworking = false } else { state.tray.remove(at: index) }
                guard model.accountID == account else { return }
                model.error = (error as? any LocalizedError)?.errorDescription ?? "\(job.label) could not be attached."
            }
        })
    }

    // Each job holds its tray place as soon as it is dropped, so Send waits for it, and its bytes are read only in its
    // turn, so a drop beyond the tray's room is never loaded.
    static func jobs(for providers: [NSItemProvider], limit: Int, store: MediaSourceStore = .shared) -> [Job] {
        providers.compactMap { provider in
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                let original = PickedFile(provider: provider, limit: limit, store: store)
                return Job(label: provider.suggestedName ?? "File") { first in try await original.prepare(keepingFirst: first) }
            }
            guard let type = [UTType.gif, .webP, .image, .pdf].first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) else { return nil }
            let name = provider.suggestedName ?? (type == .pdf ? "Document" : "photo")
            return Job(label: provider.suggestedName ?? (type == .pdf ? "Document" : "Photo")) { first in
                let copy = try await fileCopy(from: provider, type: type)
                defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
                if type != .pdf {
                    let original = PickedOriginal(try store.keep(copyOf: copy, kind: .image, name: name))
                    return try await original.prepare(keepingFirst: first, limit: limit)
                }
                let named = (name as NSString).pathExtension.isEmpty ? name + ".pdf" : name
                return PickedMedia(try await AttachmentPreparer.prepare(fileURL: copy, name: named, type: type, limit: limit))
            }
        }
    }

    static func fileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url?.isFileURL == true ? url : nil) }
        }
    }

    // The provider's file is gone once its handler returns; a file rather than data, so the provider never has to hold
    // the whole item in memory.
    private static func fileCopy(from provider: NSItemProvider, type: UTType) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(for: type) { url, _, error in
                guard let url else { return continuation.resume(throwing: error ?? AttachmentPreparer.Failure.unreadable) }
                do {
                    let folder = FileManager.default.temporaryDirectory.appending(path: "Drops/\(UUID().uuidString)", directoryHint: .isDirectory)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let copy = folder.appending(path: url.lastPathComponent)
                    try FileManager.default.copyItem(at: url, to: copy)
                    continuation.resume(returning: copy)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

// Written by the queue's work before it returns and read by its `done`, which runs after; both on the main actor.
@MainActor private final class Outcome {
    var picked: PickedMedia?
}

// A dropped file's URL is read in its turn, and a photo or video among them keeps its original once.
@MainActor private final class PickedFile {
    private let provider: NSItemProvider
    private let limit: Int
    private let store: MediaSourceStore
    private var job: (@Sendable (_ keepingFirst: Int?) async throws -> PickedMedia)?

    init(provider: NSItemProvider, limit: Int, store: MediaSourceStore) { self.provider = provider; self.limit = limit; self.store = store }

    func prepare(keepingFirst first: Int?) async throws -> PickedMedia {
        if let job { return try await job(first) }
        guard let url = await MacAttachmentIntake.fileURL(from: provider) else { throw AttachmentPreparer.Failure.unreadable }
        let made = PickedOriginal.job(file: url, limit: limit, store: store)
        job = made
        return try await made(first)
    }
}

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
}

extension PickedOriginal {
    // A photo or video file keeps a copy as its original; anything else prepares straight from where it is.
    static func job(file url: URL, limit: Int, store: MediaSourceStore) -> @Sendable (_ keepingFirst: Int?) async throws -> PickedMedia {
        let type = UTType(filenameExtension: url.pathExtension)
        guard let kind = MediaSource.kind(of: type) ?? (ConvertedVideo.isMatroska(url) ? .video : nil) else {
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
