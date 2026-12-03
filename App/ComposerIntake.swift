import MessagingCore
import Photos
import SwiftUI

// What the intake reads and reports through: the app model, or a stand-in in tests.
@MainActor protocol ComposerIntakeHost: AnyObject {
    var accountID: String { get }
    var attachmentLimit: Int { get }
    var error: String? { get set }
}

extension AppModel: ComposerIntakeHost {}

// Fills the composer's tray in the order things were picked, and prepares an edited item again in its place. A video
// too long to send whole becomes an offer to send its start; the job that found it prepares that start, so its source
// is still at hand. `reset` stops what is still preparing, which deletes what it wrote.
@MainActor @Observable final class ComposerIntake {
    typealias Job = (_ keepingFirst: Int?) async throws -> PickedMedia
    // What prepares the start once it is taken: the same job, the same rail pick, or the same edit.
    enum Source {
        case job(Job)
        case asset(PHAsset)
        case edit(UUID, MediaEdit?)
    }
    struct Offer {
        let shortening: AttachmentPreparer.Shortening
        let source: Source
    }

    private(set) var running = 0
    private(set) var offers: [Offer] = []
    var attaching: Bool { running > 0 }
    var offer: AttachmentPreparer.Shortening? { offers.first?.shortening }
    @ObservationIgnored private var batches: Task<Void, Never>?
    // Rail picks prepare one after another so the tray keeps tap order.
    @ObservationIgnored private var assetPicks: Task<Void, Never>?
    @ObservationIgnored private var inFlight: [UUID: Task<Void, Never>] = [:]

    func add(_ jobs: [Job], to state: ComposerState, model: any ComposerIntakeHost) {
        guard !jobs.isEmpty else { return }
        let account = model.accountID, sends = state.sends
        let previous = batches
        running += 1
        batches = track { [self] in
            defer { running -= 1 }
            await previous?.value
            let room = ComposerPlan.trayLimit - state.tray.count
            if jobs.count > room, !Task.isCancelled { model.error = "You can attach up to \(ComposerPlan.trayLimit) files at a time." }
            for job in jobs.prefix(max(0, room)) {
                guard !Task.isCancelled else { return }
                guard let picked = await prepare({ try await job(nil) }, model: model, account: account, source: .job(job)) else { continue }
                let preview = await AttachmentThumbnails.preview(of: picked.prepared)
                // Send took the tray, or the account changed, while this file prepared.
                guard !Task.isCancelled, state.sends == sends, model.accountID == account else { continue }
                state.tray.append(PendingAttachment(picked, preview: preview))
            }
        }
    }

    func attach(asset: PHAsset, keepingFirst first: Int? = nil, to state: ComposerState, model: any ComposerIntakeHost) async {
        let limit = model.attachmentLimit, account = model.accountID
        let previous = assetPicks
        let sends = state.sends
        let pick = track { [self] in
            await previous?.value
            // Send took the tray while this pick waited; it must not land in the next message unasked.
            guard !Task.isCancelled, state.sends == sends else { return }
            guard state.tray.count < ComposerPlan.trayLimit else {
                model.error = "You can attach up to \(ComposerPlan.trayLimit) files at a time."
                return
            }
            let original = PickedOriginal(MediaSource(kind: asset.mediaType == .video ? .video : .image, origin: .library(asset),
                                                      name: asset.mediaType == .video ? "video" : "photo"))
            let job = { try await original.prepare(keepingFirst: first, limit: limit) }
            guard let picked = await prepare(job, model: model, account: account, fallback: "This photo could not be attached.", source: .asset(asset))
            else { return }
            let preview = await AttachmentThumbnails.preview(of: picked.prepared)
            guard !Task.isCancelled, state.sends == sends, model.accountID == account else { return }
            var item = PendingAttachment(picked, preview: preview)
            item.assetIdentifier = asset.localIdentifier
            state.tray.append(item)
        }
        assetPicks = pick
        await pick.value
    }

    // Prepares the item again from its original with `edit` (nil for the whole original), in its place. The edit the
    // item first came with needs no new encode.
    func edit(_ id: UUID, to edit: MediaEdit?, state: ComposerState, model: any ComposerIntakeHost) {
        guard let index = state.tray.firstIndex(where: { $0.id == id }), let editable = state.tray[index].editable else { return }
        guard edit != editable.baseline else { return revert(id, state: state) }
        guard edit != editable.edit else { return }
        let account = model.accountID, sends = state.sends, limit = model.attachmentLimit, source = editable.source
        let previous = batches
        running += 1
        state.tray[index].reworking = true
        batches = track { [self] in
            defer {
                running -= 1
                state.tray.firstIndex { $0.id == id }.map { state.tray[$0].reworking = false }
            }
            await previous?.value
            guard !Task.isCancelled, state.tray.contains(where: { $0.id == id }) else { return }
            let job = { PickedMedia(try await AttachmentPreparer.prepare(source, edit: edit, limit: limit), source: source, edit: edit) }
            guard let picked = await prepare(job, model: model, account: account, fallback: "This edit could not be saved.", source: .edit(id, edit))
            else { return }
            let preview = await AttachmentThumbnails.preview(of: picked.prepared)
            guard !Task.isCancelled, state.sends == sends, model.accountID == account,
                  let index = state.tray.firstIndex(where: { $0.id == id }) else { return }
            state.tray[index].apply(picked, preview: preview)
        }
    }

    func revert(_ id: UUID, state: ComposerState) {
        guard let index = state.tray.firstIndex(where: { $0.id == id }), !state.tray[index].reworking else { return }
        state.tray[index].revert()
    }

    func answer(_ shortening: AttachmentPreparer.Shortening, accepted: Bool, state: ComposerState, model: any ComposerIntakeHost) {
        guard let index = offers.firstIndex(where: { $0.shortening.id == shortening.id }) else { return }
        let offer = offers.remove(at: index)
        guard accepted else { return }
        switch offer.source {
        case .job(let job): add([{ _ in try await job(shortening.seconds) }], to: state, model: model)
        case .asset(let asset): Task { await attach(asset: asset, keepingFirst: shortening.seconds, to: state, model: model) }
        case .edit(let id, let edit):
            let trim = edit?.trim ?? VideoTrim.first(shortening.seconds)
            self.edit(id, to: .video(trim.keepingFirst(shortening.seconds)), state: state, model: model)
        }
    }

    func reset() {
        offers = []
        inFlight.values.forEach { $0.cancel() }
        inFlight = [:]
    }

    // Returns once the batches and picks started so far have ended.
    func settled() async {
        await batches?.value
        await assetPicks?.value
    }

    // Each task leaves the set as it ends, so `reset` cancels only work still running.
    private func track(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await work()
            self?.inFlight[id] = nil
        }
        inFlight[id] = task
        return task
    }

    private func prepare(_ job: () async throws -> PickedMedia, model: any ComposerIntakeHost, account: String,
                         fallback: String = "This file could not be attached.", source: Source) async -> PickedMedia? {
        do {
            let picked = try await job()
            return model.accountID == account && !Task.isCancelled ? picked : nil
        } catch AttachmentPreparer.Failure.tooLong(let seconds) {
            guard model.accountID == account, !Task.isCancelled else { return nil }
            offers.append(Offer(shortening: .init(seconds: seconds), source: source))
        } catch {
            guard model.accountID == account, !Task.isCancelled else { return nil }
            model.error = (error as? any LocalizedError)?.errorDescription ?? fallback
        }
        return nil
    }
}
