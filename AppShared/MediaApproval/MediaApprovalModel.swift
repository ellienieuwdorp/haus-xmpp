import AVFoundation
import ImageIO
import MessagingCore
import Observation
import UIKit

// The state behind the approval screen. Only the page on screen holds a decoded photo or a player; every other page
// keeps its edit and a small preview.
@MainActor @Observable final class MediaApprovalModel {
    enum Page {
        case photo(PhotoEditState)
        case animation(AnimatedImageFrames)
        case video(VideoEditSession, TrimPlayer)
        case file(name: String, bytes: Int?)
        case failed(String)
    }
    enum Tool { case crop, draw }

    private(set) var items: [MediaApprovalItem] { didSet { actions.itemsChanged(items) } }
    var focus: UUID? { didSet { if started, focus != oldValue { loadPage() } } }
    private(set) var page: (id: UUID, content: Page)?
    // The photo on screen as it will be sent.
    private(set) var shown: UIImage?
    private(set) var previews: [UUID: UIImage] = [:]
    // How much of the page's WebM video is converted, while that runs.
    private(set) var converting: (id: UUID, fraction: Double)?
    var tool: Tool?
    var caption: String { didSet { if caption != oldValue { actions.captionChanged(caption) } } }
    private(set) var sending = false
    // What Send is preparing, while it does.
    private(set) var preparing: AttachmentStageFeed?
    private(set) var offer: AttachmentPreparer.Shortening?
    var notice: String?

    let request: MediaApprovalRequest
    @ObservationIgnored private let actions: MediaApprovalActions
    @ObservationIgnored private var offered: UUID?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private var previewing: Task<Void, Never>?
    @ObservationIgnored private var dispatch: Task<Void, Never>?
    @ObservationIgnored private var adding = false
    // The view around this one makes a model each time it updates and shows only the first, so `init` neither loads
    // anything nor reads what is observed.
    @ObservationIgnored private var started = false

    // Sharp enough for a page part-way through a swipe.
    nonisolated static let previewPixels = 640

    init(_ request: MediaApprovalRequest, actions: MediaApprovalActions) {
        self.request = request
        self.actions = actions
        items = request.items
        caption = request.caption
        notice = request.notice
        focus = request.focus ?? request.items.last?.id
        previews = Dictionary(request.items.compactMap { item in item.placeholder.map { (item.id, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    func start() {
        guard page == nil else { return }
        started = true
        loadPage()
        loadPreviews()
    }

    func stop() {
        loading?.cancel()
        watching?.cancel()
        previewing?.cancel()
        dispatch?.cancel()
        closePage()
    }

    var focused: MediaApprovalItem? { items.first { $0.id == focus } }
    var canAdd: Bool { actions.addMore != nil }
    var video: (session: VideoEditSession, player: TrimPlayer)? {
        guard let page, page.id == focus, case .video(let session, let player) = page.content else { return nil }
        return (session, player)
    }
    var photo: PhotoEditState? {
        guard let page, page.id == focus, case .photo(let state) = page.content else { return nil }
        return state
    }

    func remove(_ id: UUID) {
        guard items.count > 1, let index = items.firstIndex(where: { $0.id == id }) else { return }
        items.remove(at: index)
        previews[id] = nil
        if focus == id { focus = items[min(index, items.count - 1)].id }
    }

    func addMore() {
        guard let add = actions.addMore, !adding else { return }
        adding = true
        video?.player.pause()
        Task {
            defer { adding = false }
            guard let next = await add(items), !next.isEmpty else { return }
            let known = Set(items.map(\.id))
            items = next
            for item in next where previews[item.id] == nil { previews[item.id] = item.placeholder }
            if let added = next.last(where: { !known.contains($0.id) }) { focus = added.id }
            if focused == nil { focus = next.last?.id }
            loadPreviews()
        }
    }

    func apply(_ edit: ImageEdit) {
        guard let photo, let index = items.firstIndex(where: { $0.id == focus }) else { return }
        items[index].edit = edit.isOriginal ? nil : .image(edit)
        show(photo, drawing: edit.drawing)
    }

    func trimmed() {
        guard let video, let index = items.firstIndex(where: { $0.id == focus }) else { return }
        items[index].edit = video.session.result
        preview(items[index])
    }

    private func show(_ state: PhotoEditState, drawing: CGImage?) {
        let edit = state.edit(drawing: drawing, strokes: nil)
        guard let image = edit.isOriginal ? state.image : MediaEditRenderer.render(state.image, edit: edit, maxPixels: .max) else { return }
        shown = UIImage(cgImage: image)
        if let focus { previews[focus] = AttachmentPreparer.scaled(image, toFit: Self.previewPixels).map { UIImage(cgImage: $0) } }
    }

    func send() {
        guard !sending else { return }
        video?.player.pause()
        sending = true
        if !request.showsProgress { keepOnlyPicture() }
        let feed = AttachmentStageFeed()
        preparing = feed
        dispatch = Task {
            let outcome = await AttachmentStage.$reporter.withValue(feed.reporter) { await actions.send(items, caption) }
            feed.stop()
            if preparing === feed { preparing = nil }
            sending = false
            if started, page == nil, outcome != .done { loadPage() }
            switch outcome {
            case .done, .cancelled: break
            case .refused(let reason): notice = reason
            case .tooLong(let item, let seconds):
                offered = item
                focus = item
                offer = .init(seconds: seconds)
            }
        }
    }

    // An extension has too little memory to prepare photos beside what its tools work on.
    private func keepOnlyPicture() {
        guard photo != nil, let shown, let focus else { return }
        previews[focus] = shown
        closePage()
    }

    func stopSending() { dispatch?.cancel() }

    // Which of several files Send is on, such as "2 of 3".
    func position(of stage: AttachmentStage) -> String? {
        guard items.count > 1, let item = stage.item, let index = items.firstIndex(where: { $0.id == item }) else { return nil }
        return "\(index + 1) of \(items.count)"
    }

    func answer(_ shortening: AttachmentPreparer.Shortening, accepted: Bool) {
        guard offer?.id == shortening.id else { return }
        offer = nil
        guard accepted, let index = items.firstIndex(where: { $0.id == offered }) else { return }
        items[index].shorten(to: shortening.seconds)
        // The page shows what is sent now: a shorter selection, or a still in place of an animation.
        loadPage()
        send()
    }

    func cancel() {
        video?.player.pause()
        dispatch?.cancel()
        actions.cancel(caption)
    }

    private func closePage() {
        if case .video(_, let player) = page?.content { player.stop() }
        page = nil
        shown = nil
        watching?.cancel()
        converting = nil
    }

    private func loadPage() {
        loading?.cancel()
        closePage()
        guard let item = focused else { return }
        let limit = request.limit
        watch(item)
        loading = Task {
            let content = await Self.content(of: item, limit: limit)
            guard !Task.isCancelled, focus == item.id else {
                if case .video(_, let player) = content { player.stop() }
                return
            }
            if case .photo(let state) = content { show(state, drawing: item.edit?.image?.drawing) }
            page = (item.id, content)
        }
    }

    private func watch(_ item: MediaApprovalItem) {
        guard case .picked(let picked) = item.original else { return }
        watching = Task {
            guard let source = try? await picked.get(), source.kind == .video, !Task.isCancelled else { return }
            for await fraction in source.conversionProgress() where focus == item.id && page == nil {
                converting = (item.id, fraction)
            }
            if converting?.id == item.id { converting = nil }
        }
    }

    private static func content(of item: MediaApprovalItem, limit: Int) async -> Page {
        do {
            switch item.original {
            case .prepared(let prepared) where prepared.isAnimation: return .animation(AnimatedImageFrames(data: prepared.data))
            case .prepared(let prepared): return .file(name: prepared.name, bytes: prepared.data.count)
            case .picked(let picked):
                let source = try await picked.get()
                switch source.kind {
                case .file: return filePage(source)
                case .video:
                    do {
                        let session = try await VideoEditSession.load(source, trim: item.edit?.trim, limit: limit)
                        return .video(session, TrimPlayer(asset: session.asset, trim: session.trim))
                    } catch is MediaSource.SendsAsFile {
                        return filePage(source)
                    }
                case .image:
                    if item.edit == nil, let frames = try await animation(source) { return .animation(frames) }
                    return .photo(try await PhotoEditState.load(source, edit: item.edit?.image))
                }
            }
        } catch AttachmentPreparer.Failure.needsApp {
            return .failed(AttachmentPreparer.Failure.needsApp.errorDescription ?? "")
        } catch {
            return .failed(AttachmentPreparer.Failure.unreadable.errorDescription ?? "")
        }
    }

    private nonisolated static func filePage(_ source: MediaSource) -> Page {
        // The page leaves out a size that cannot be read.
        let size = source.fileURL.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
        return .file(name: source.name, bytes: size)
    }

    // Sent as it came, so it plays here and has no tools; nil for a still.
    private nonisolated static func animation(_ source: MediaSource) async throws -> AnimatedImageFrames? {
        let data = try await source.imageData()
        return AnimatedImageFile(data) == nil ? nil : AnimatedImageFrames(data: data)
    }

    // One after another, so only one original is open at a time.
    private func loadPreviews() {
        previewing?.cancel()
        previewing = Task {
            for item in items where !Task.isCancelled && (previews[item.id] == nil || previews[item.id] === item.placeholder) {
                await loadPreview(item)
            }
        }
    }

    private func preview(_ item: MediaApprovalItem) {
        Task { await loadPreview(item) }
    }

    private func loadPreview(_ item: MediaApprovalItem) async {
        guard let image = await Self.preview(of: item, limit: request.limit) else { return }
        // Edited or removed meanwhile: the page has made a newer one.
        guard !Task.isCancelled, items.first(where: { $0.id == item.id })?.edit == item.edit else { return }
        previews[item.id] = UIImage(cgImage: image)
    }

    private nonisolated static func preview(of item: MediaApprovalItem, limit: Int) async -> CGImage? {
        guard case .picked(let picked) = item.original, let source = try? await picked.get() else { return nil }
        switch source.kind {
        case .file: return nil
        case .image:
            guard let images = try? await source.imageSource() else { return nil }
            return MediaEditRenderer.render(images, edit: item.edit?.image ?? ImageEdit(), maxPixels: previewPixels)
        case .video:
            guard let asset = try? await source.videoAsset(limit: limit) else { return nil }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: previewPixels, height: previewPixels)
            return try? await generator.image(at: item.edit?.trim?.range.start ?? .zero).image
        }
    }
}
