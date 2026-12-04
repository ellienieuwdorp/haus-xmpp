import MessagingCore
import SwiftUI
import UniformTypeIdentifiers

// The app's approval screen inside the share sheet.
struct ShareMediaView: View {
    let model: ShareModel
    let media: ShareMedia
    let returns: Bool
    let cancel: () -> Void

    var body: some View {
        MediaApprovalView(media.request(for: model, returns: returns), actions: media.actions(for: model, cancel: cancel))
            .safeAreaPadding(.top, 8)
            .environment(\.colorScheme, .dark)
            .toolbarVisibility(.hidden, for: .navigationBar)
            .navigationBarBackButtonHidden()
    }
}

// Outlives the approval screen, so going back to the chats keeps the edits and the caption. Each original is a file that
// is deleted with the last item holding it.
@MainActor final class ShareMedia {
    private var items: [MediaApprovalItem]?
    private var caption: String?
    private var made: [UUID: PickedMedia] = [:]
    private var told = false

    // The first page has its picture by the time it slides in.
    func prepare(for model: ShareModel) async {
        guard let first = model.files.first, let file = first.file, let type = first.type?.preferredMIMEType else { return }
        let preview = await AttachmentThumbnails.image(for: file, mediaType: type)
        guard items == nil else { return }
        items = Self.items(of: model)
        if items?.isEmpty == false { items?[0].placeholder = preview }
    }

    func request(for model: ShareModel, returns: Bool) -> MediaApprovalRequest {
        let items = items ?? Self.items(of: model)
        self.items = items
        var request = MediaApprovalRequest(items: items, caption: caption ?? model.text, recipients: model.selectedChats.map(\.displayTitle),
                                           limit: model.attachmentLimit, focus: items.first?.id)
        request.returns = returns
        request.showsProgress = false
        if !told { request.notice = ShareCopy.leftOut(skipped: model.leftOut.skipped, unreadable: model.leftOut.unreadable) }
        return request
    }

    func actions(for model: ShareModel, cancel: @escaping () -> Void) -> MediaApprovalActions {
        MediaApprovalActions(send: { [weak self] items, caption in
            guard let self else { return .cancelled }
            return await send(items, caption: caption, model: model)
        }, cancel: { [weak self] caption in
            self?.caption = caption
            self?.told = true
            cancel()
        }, captionChanged: { [weak self] in self?.caption = $0 }, itemsChanged: { [weak self] in
            self?.items = $0
            model.keep(Set($0.map(\.id)))
        })
    }

    private func send(_ items: [MediaApprovalItem], caption: String, model: ShareModel) async -> MediaApprovalOutcome {
        let limit = model.attachmentLimit
        let outgoing = items.map { item in
            ShareModel.Outgoing(id: item.id) { [weak self] in
                var item = item
                if let ready = self?.made[item.id] { item.ready = ready }
                let picked = try await item.prepare(limit: limit)
                self?.made[item.id] = picked
                return picked.prepared
            }
        }
        switch await model.submit(outgoing, text: caption).value {
        case .tooLong(let item, let seconds)?: return .tooLong(item: item, seconds: seconds)
        case .refused(let reason)?: return .refused(reason)
        case .cancelled?: return .cancelled
        case nil: return .done
        }
    }

    private static func items(of model: ShareModel) -> [MediaApprovalItem] { model.files.compactMap(item) }

    private static func item(_ shared: SharedItem) -> MediaApprovalItem? {
        guard let file = shared.file else { return nil }
        let kind: MediaSource.Kind = switch shared.kind {
        case .image: .image
        case .video: .video
        case .file, .link, .text: .file
        }
        return MediaApprovalItem(id: shared.id, .picked(PickedOriginal(MediaSource(kind: kind, origin: .file(file), name: shared.name))))
    }
}
