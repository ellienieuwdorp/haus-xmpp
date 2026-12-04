import MessagingCore
import Photos
import SwiftUI

// Made to send. It waits here while Send works through the tray, and stays when a send is refused or paused.
struct PendingAttachment: Identifiable {
    let id: UUID
    let picked: PickedMedia
    let preview: UIImage?
    var assetIdentifier: String?

    var prepared: PreparedAttachment { picked.prepared }

    // For the approval screen, with the original to edit further when there is one.
    var item: MediaApprovalItem {
        let original = picked.source.map { MediaApprovalItem.Original.picked(PickedOriginal($0)) } ?? .prepared(prepared)
        var item = MediaApprovalItem(id: id, original, edit: picked.edit)
        item.ready = picked
        item.assetIdentifier = assetIdentifier
        item.placeholder = preview
        return item
    }

    // The originals of items that left the tray go now rather than whenever their last holder lets go.
    static func discardSources(of old: [PendingAttachment], keeping new: [PendingAttachment]) {
        let kept = Set(new.compactMap { $0.picked.source.map(ObjectIdentifier.init) })
        for item in old {
            guard let source = item.picked.source, !kept.contains(ObjectIdentifier(source)) else { continue }
            source.discard()
        }
    }
}

struct AttachmentTray: View {
    let items: [PendingAttachment]
    // While Send works through the tray, removing an item could no longer stop it going out.
    let frozen: Bool
    let onRemove: (UUID) -> Void
    let onOpen: (UUID) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in tile(item, index: index) }
            }
            .padding(.horizontal, 10)
            // Room above the tiles for the remove buttons' hit areas, which reach past the top edge.
            .padding(.top, 14)
        }
        .scrollIndicators(.hidden)
        // Leaves the tiles as far from the composer's top edge as from its sides; the rest of that room is above it.
        .padding(.top, -4)
        .accessibilityIdentifier("attachmentTray")
    }

    private func tile(_ item: PendingAttachment, index: Int) -> some View {
        let attachment = item.prepared
        let kind = attachment.mediaType.hasPrefix("image/") ? "Photo" : attachment.mediaType.hasPrefix("video/") ? "Video" : attachment.name
        // Photos all share one name, so the position tells VoiceOver users which one a control means.
        let label = items.count > 1 ? "\(kind), \(index + 1) of \(items.count)" : kind
        return Group {
            if let preview = item.preview {
                // Fill a fixed square rather than framing the image, so its accessibility frame is the tile's.
                Color.clear.frame(width: 64, height: 64)
                    .overlay { Image(uiImage: preview).resizable().scaledToFill() }
                    .clipped()
                    .overlay(alignment: .bottomLeading) {
                        if attachment.mediaType.hasPrefix("video/") {
                            Image(systemName: "video.fill").font(.system(size: 11)).foregroundStyle(.white).shadow(radius: 2).padding(6)
                        }
                    }
            } else {
                fileCard(attachment)
            }
        }
        .overlay(alignment: .bottomTrailing) { if item.picked.edit != nil { EditedBadge() } }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture { if !frozen { onOpen(item.id) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(item.picked.edit == nil ? "" : "Edited")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("attachmentTile")
        .overlay(alignment: .topTrailing) {
            // The hit area reaches above the tile so a tap on the middle of the tile opens it instead.
            Button { onRemove(item.id) } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 20))
                    .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.55))
                    .padding(.top, 18).padding(.trailing, 4)
                    .frame(width: 44, height: 44, alignment: .topTrailing).contentShape(Rectangle())
            }
            .offset(y: -14)
            .disabled(frozen)
            .accessibilityLabel("Remove \(label)").accessibilityIdentifier("removeAttachment")
        }
    }

    private func fileCard(_ attachment: PreparedAttachment) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.fill").font(.title3).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.name).font(.footnote.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.data.count), countStyle: .file))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.leading, 10).padding(.trailing, 30)
        .frame(width: 168, height: 64, alignment: .leading)
        .background(Color(uiColor: .tertiarySystemFill))
    }
}

// Marks a tile whose photo or video was edited.
private struct EditedBadge: View {
    var body: some View {
        Image(systemName: "pencil")
            .font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
            .frame(width: 18, height: 18)
            .background(.black.opacity(0.55), in: Circle())
            .padding(4)
            .accessibilityHidden(true)
    }
}

// What the composer adds to what it already holds.
enum ComposerMediaStart {
    case recent(PHAsset, UIImage?)
    case photos, camera, files
    case pasted([MediaApprovalItem])
    case tray(UUID)
}

struct ComposerMediaChat {
    let name: String
    let captionPlaceholder: String
    let canSend: () -> Bool
    let send: () -> Void
}

extension ComposerState {
    // Over the whole screen and above the chat. What is in the tray comes along; closing without sending leaves it as it was.
    func openMedia(_ start: ComposerMediaStart, in chat: ComposerMediaChat, model: AppModel) {
        guard mediaFlow == nil, !dispatching, var top = fieldAnchor?.window?.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        var request = MediaApprovalRequest(items: tray.map(\.item), caption: typed, recipients: [chat.name],
                                           captionPlaceholder: chat.captionPlaceholder, limit: model.attachmentLimit)
        var begin = MediaFlowController.Start.items
        switch start {
        case .tray(let id): request.focus = id
        case .photos: begin = .photos
        case .camera: begin = .camera
        case .files: begin = .files
        case .recent(let asset, let image): request.items.append(.library(asset, showing: image))
        case .pasted(let items): request.add(pasted: items, limit: ComposerPlan.trayLimit)
        }
        let adds = if case .tray = start { false } else { true }
        if adds, tray.count >= ComposerPlan.trayLimit {
            model.error = "You can attach up to \(ComposerPlan.trayLimit) files at a time."
            return
        }
        closeAttachments()
        focused = false
        let flow = MediaFlowController(begin, request: request, limit: ComposerPlan.trayLimit, actions: approval(start, in: chat, model: model),
                                       abandoned: { [weak self] in self?.closeMedia(reopening: start) })
        mediaFlow = flow
        flow.present(over: top)
    }

    private func approval(_ start: ComposerMediaStart, in chat: ComposerMediaChat, model: AppModel) -> MediaApprovalActions {
        let intake = ComposerIntake(), account = model.accountID
        return MediaApprovalActions(send: { [weak self] items, caption in
            guard let self, model.accountID == account else { return .cancelled }
            let outcome = await intake.fill(self, with: items, host: model)
            guard outcome == .done else { return outcome }
            guard mediaFlow != nil else { return .cancelled }
            draft = caption
            draftAtSendTouch = nil
            closeMedia(reopening: nil)
            // Otherwise everything waits in the composer, which says why.
            if chat.canSend() { chat.send() }
            return .done
        }, cancel: { [weak self] caption in
            self?.draft = caption
            self?.closeMedia(reopening: start)
        }, captionChanged: { [weak self] in self?.draft = $0 })
    }

    // Closing without sending goes back to where the pick began.
    func closeMedia(reopening start: ComposerMediaStart?) {
        guard let flow = mediaFlow else { return }
        mediaFlow = nil
        let back: () -> Void = { [weak self] in
            switch start {
            case .recent, .photos, .camera: self?.attachmentsOpen = true
            case .files, .pasted: self?.showKeyboard()
            case .tray, nil: break
            }
        }
        // Dismissed by its presenter, a picker still up goes with it in one animation.
        flow.presentingViewController?.dismiss(animated: true, completion: back)
    }
}

private extension MediaApprovalItem {
    static func library(_ asset: PHAsset, showing image: UIImage?) -> MediaApprovalItem {
        let isVideo = asset.mediaType == .video
        var item = MediaApprovalItem(.picked(PickedOriginal(MediaSource(kind: isVideo ? .video : .image, origin: .library(PhotoLibraryOriginal(asset: asset)),
                                                                        name: isVideo ? "video" : "photo"))))
        item.assetIdentifier = asset.localIdentifier
        item.placeholder = image
        return item
    }
}

#if DEBUG
extension ComposerState {
    // `-haus-seed-tray`, for UI tests: the sample chat's tray starts with the demo photo and a demo video, which the
    // simulator's photo library does not have. Once per launch.
    @MainActor private static var seeded = false

    func seedDemoTray(model: AppModel, chatID: String) {
        guard model.isDemo, chatID == DemoSamples.alex, !Self.seeded, ProcessInfo.processInfo.arguments.contains("-haus-seed-tray") else { return }
        Self.seeded = true
        let photo = PickedOriginal {
            try MediaSourceStore.shared.keep(DemoMedia.pierPhotoJPEG() ?? Data(), kind: .image, name: "pier", fileExtension: "jpg")
        }
        let video = PickedOriginal {
            let clip = await DemoMedia.clipMP4(.sunset, width: 360, height: 640, seconds: 6) ?? Data()
            return try MediaSourceStore.shared.keep(clip, kind: .video, name: "sunset", fileExtension: "mp4")
        }
        Task { _ = await ComposerIntake().fill(self, with: [photo, video].map { MediaApprovalItem(.picked($0)) }, host: model) }
    }
}
#endif
