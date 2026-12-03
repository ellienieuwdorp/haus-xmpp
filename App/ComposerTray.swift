import MessagingCore
import SwiftUI

struct PendingAttachment: Identifiable {
    let id = UUID()
    private(set) var prepared: PreparedAttachment
    private(set) var preview: UIImage?
    var assetIdentifier: String?
    // Nil for a file that is neither a photo nor a video.
    private(set) var editable: EditableMedia?
    // Prepared again after an edit; Send waits for it.
    var reworking = false

    init(_ picked: PickedMedia, preview: UIImage?) {
        prepared = picked.prepared
        self.preview = preview
        editable = EditableMedia(picked, preview: preview)
    }

    var isEdited: Bool { editable?.isEdited ?? false }

    mutating func apply(_ picked: PickedMedia, preview: UIImage?) {
        prepared = picked.prepared
        self.preview = preview
        editable?.edit = picked.edit
    }

    mutating func revert() {
        guard let editable else { return }
        prepared = editable.original
        preview = editable.originalPreview
        self.editable?.edit = editable.baseline
    }

    // The originals of items that left the tray go now rather than whenever their last holder lets go.
    static func discardSources(of old: [PendingAttachment], keeping new: [PendingAttachment]) {
        let kept = Set(new.compactMap { $0.editable.map { ObjectIdentifier($0.source) } })
        for item in old {
            guard let source = item.editable?.source, !kept.contains(ObjectIdentifier(source)) else { continue }
            source.discard()
        }
    }
}

struct AttachmentTray: View {
    let items: [PendingAttachment]
    // While Send works through the tray, removing an item could no longer stop it going out.
    let frozen: Bool
    let onRemove: (UUID) -> Void
    let onEdit: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if items.count > 1 {
                Text("\(items.count) attachments").font(.caption).foregroundStyle(.secondary).padding(.leading, 14)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in tile(item, index: index) }
                }
                .padding(.horizontal, 10)
                // Room above the tiles for the remove buttons' hit areas, which reach past the top edge.
                .padding(.top, 14)
            }
            .scrollIndicators(.hidden)
        }
        .accessibilityIdentifier("attachmentTray")
    }

    private func canEdit(_ item: PendingAttachment) -> Bool { item.editable != nil && !item.reworking && !frozen }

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
                            Image(systemName: "video.fill").font(.caption2).foregroundStyle(.white).shadow(radius: 2).padding(6)
                        }
                    }
            } else {
                fileCard(attachment)
            }
        }
        .overlay { if item.reworking { ZStack { Color.black.opacity(0.35); ProgressView().tint(.white) } } }
        .overlay(alignment: .bottomTrailing) { if item.isEdited, !item.reworking { EditedBadge() } }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture { if canEdit(item) { onEdit(item.id) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(item.reworking ? "Preparing" : item.isEdited ? "Edited" : "")
        .accessibilityAddTraits(item.editable != nil ? .isButton : [])
        .accessibilityAction(named: "Edit") { if canEdit(item) { onEdit(item.id) } }
        .accessibilityIdentifier("attachmentTile")
        .overlay(alignment: .topTrailing) {
            // The hit area reaches above the tile so a tap on the middle of the tile edits it instead.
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

extension ComposerState {
    // Over the whole screen and above the chat, which stays open beneath it as it does under the photo viewer. Done
    // prepares the item again from its original, in its place.
    func openEditor(_ id: UUID, model: AppModel) {
        guard editor == nil, let item = tray.first(where: { $0.id == id }), let editable = item.editable,
              var top = fieldAnchor?.window?.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        closeAttachments()
        focused = false
        editingAttachment = id
        let account = model.accountID
        let editor = MediaEditorView(source: editable.source, edit: editable.edit, isEdited: item.isEdited, limit: model.attachmentLimit) { [weak self] edit in
            guard let self else { return }
            closeEditor()
            if model.accountID == account { intake.edit(id, to: edit, state: self, model: model) }
        } onRevert: { [weak self] in
            guard let self else { return }
            closeEditor()
            intake.revert(id, state: self)
        } onCancel: { [weak self] in
            self?.closeEditor()
        }
        let host = UIHostingController(rootView: editor)
        host.modalPresentationStyle = .overFullScreen
        // A black stage in either appearance, as in the photo viewer.
        host.overrideUserInterfaceStyle = .dark
        // Over the full screen the editor's hidden status bar holds only while it captures the status bar from the chat.
        host.modalPresentationCapturesStatusBarAppearance = true
        host.view.backgroundColor = .black
        self.editor = host
        top.present(host, animated: true)
    }

    func closeEditor() {
        editingAttachment = nil
        editor?.dismiss(animated: true)
        editor = nil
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
        let limit = model.attachmentLimit
        intake.add([
            { first in
                let jpeg = DemoMedia.pierPhotoJPEG() ?? Data()
                let photo = PickedOriginal(try MediaSourceStore.shared.keep(jpeg, kind: .image, name: "pier", fileExtension: "jpg"))
                return try await photo.prepare(keepingFirst: first, limit: limit)
            },
            { first in
                let clip = await DemoMedia.clipMP4(.sunset, width: 360, height: 640, seconds: 6) ?? Data()
                let video = PickedOriginal(try MediaSourceStore.shared.keep(clip, kind: .video, name: "sunset", fileExtension: "mp4"))
                return try await video.prepare(keepingFirst: first, limit: limit)
            },
        ], to: self, model: model)
    }
}
#endif
