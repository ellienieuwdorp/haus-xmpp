import AppKit
import MessageStore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import MessagingCore

// Refused where the composer would refuse them: no composer, a server without uploads, an edit in progress.
struct MacAttachmentDrop: DropDelegate {
    static let types: [UTType] = [.fileURL, .image, .pdf]
    let model: AppModel
    let chatID: String
    let intent: MacComposerIntent
    @Binding var targeted: Bool

    private var canAttach: Bool {
        model.canSendAttachments && !model.composerless(chatID) && intent.editing == nil
    }

    func validateDrop(info: DropInfo) -> Bool { canAttach && info.hasItemsConforming(to: Self.types) }
    func dropEntered(info: DropInfo) { targeted = validateDrop(info: info) }
    func dropExited(info: DropInfo) { targeted = false }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: validateDrop(info: info) ? .copy : .forbidden) }

    func performDrop(info: DropInfo) -> Bool {
        targeted = false
        guard validateDrop(info: info) else { return false }
        let state = MacComposerDrafts.state(account: model.accountID, chat: chatID)
        let jobs = MacAttachmentIntake.jobs(for: info.itemProviders(for: Self.types), limit: model.attachmentLimit)
        MacAttachmentIntake.add(jobs, to: state, model: model)
        intent.focusComposer()
        return true
    }
}

struct MacAttachmentTray: View {
    let items: [MacTrayItem]
    // While Send works through the tray, removing an item could no longer stop it going out.
    let frozen: Bool
    var focus: FocusState<MacComposerControl?>.Binding
    let onRemove: (UUID) -> Void
    let onEdit: (UUID) -> Void
    @State private var hovered: UUID?

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in tile(item, index: index) }
            }
            .padding(.horizontal, 10)
        }
        .scrollIndicators(.never)
        .padding(.top, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Attachments")
        .accessibilityIdentifier("attachmentTray")
    }

    private func tile(_ item: MacTrayItem, index: Int) -> some View {
        let kind = item.prepared.map { $0.mediaType.hasPrefix("image/") ? "Photo" : $0.mediaType.hasPrefix("video/") ? "Video" : $0.name } ?? item.label
        // Photos all share one name, so the position tells VoiceOver users which one a control means.
        let label = items.count > 1 ? "\(kind), \(index + 1) of \(items.count)" : kind
        return Group {
            if let prepared = item.prepared {
                if let preview = item.preview {
                    // Fill a fixed square rather than framing the image, so its accessibility frame is the tile's.
                    Color.clear.frame(width: 64, height: 64)
                        .overlay { Image(nsImage: preview).resizable().scaledToFill() }
                        .clipped()
                        .overlay(alignment: .bottomLeading) {
                            if prepared.mediaType.hasPrefix("video/") {
                                Image(systemName: "video.fill").font(.caption2).foregroundStyle(.white).shadow(radius: 2).padding(6)
                            }
                        }
                } else {
                    card(name: prepared.name, detail: ByteCountFormatter.string(fromByteCount: Int64(prepared.data.count), countStyle: .file)) {
                        Image(systemName: "doc.fill").font(.title3).foregroundStyle(.tint)
                    }
                }
            } else {
                let stage = item.stage?.shown
                card(name: item.label, detail: stage?.text ?? "Waiting…", fraction: stage?.fraction) { ProgressView().controlSize(.small) }
            }
        }
        .overlay { if item.reworking { reworkingVeil(item.stage?.shown) } }
        .overlay(alignment: .bottomTrailing) { if item.isEdited, !item.reworking { MacEditedBadge() } }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture(count: 2) { if canEdit(item) { onEdit(item.id) } }
        .onHover { hovered = $0 ? item.id : (hovered == item.id ? nil : hovered) }
        .contextMenu {
            if item.editable != nil { Button("Edit…") { onEdit(item.id) }.disabled(!canEdit(item)) }
            Button("Remove") { onRemove(item.id) }.disabled(frozen)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(item.preview != nil ? .isImage : .isStaticText)
        .accessibilityLabel(accessibilityLabel(item, label: label))
        .accessibilityValue(accessibilityValue(item))
        .accessibilityAction(named: "Edit") { if canEdit(item) { onEdit(item.id) } }
        .overlay(alignment: .topLeading) { if item.editable != nil { editButton(item, label: label) } }
        .overlay(alignment: .topTrailing) {
            Button { onRemove(item.id) } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 16))
                    .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.55))
                    .padding(3)
                    .frame(width: 28, height: 28, alignment: .topTrailing).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(frozen)
            .focused(focus, equals: .removeAttachment(item.id))
            .help("Remove")
            .accessibilityLabel("Remove \(label)")
            .accessibilityIdentifier("removeAttachment")
        }
    }

    private func canEdit(_ item: MacTrayItem) -> Bool { item.canEdit && !frozen }

    // The stage as VoiceOver's label, its percent as the value, read when asked rather than at every step.
    private func accessibilityLabel(_ item: MacTrayItem, label: String) -> String {
        guard item.prepared == nil || item.reworking else { return label }
        return "\(label), \(item.stage?.shown?.accessibilityLabel ?? "waiting")"
    }

    private func accessibilityValue(_ item: MacTrayItem) -> String {
        let percent = item.prepared == nil || item.reworking ? item.stage?.shown?.formattedPercent : nil
        return [percent, item.isEdited ? "Edited" : nil].compactMap(\.self).joined(separator: ", ")
    }

    // An edit encoding again over the photo or video it replaces.
    private func reworkingVeil(_ stage: AttachmentStage?) -> some View {
        ZStack {
            Color.black.opacity(0.45)
            if let fraction = stage?.fraction {
                ProgressView(value: fraction).progressViewStyle(.circular).controlSize(.small).tint(.white)
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    // Shown while the pointer is over the tile or keyboard focus is on one of its buttons; always in the key loop.
    private func editButton(_ item: MacTrayItem, label: String) -> some View {
        let shown = hovered == item.id || [.editAttachment(item.id), .removeAttachment(item.id)].contains(focus.wrappedValue)
        return Button { onEdit(item.id) } label: {
            Image(systemName: "pencil.circle.fill").font(.system(size: 16))
                .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.55))
                .padding(3)
                .frame(width: 28, height: 28, alignment: .topLeading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canEdit(item))
        .opacity(shown && canEdit(item) ? 1 : 0)
        .focused(focus, equals: .editAttachment(item.id))
        .help("Edit")
        .accessibilityLabel("Edit \(label)")
        .accessibilityIdentifier("editAttachment")
    }

    // A bar under the detail while `fraction` is known.
    private func card(name: String, detail: String, fraction: Double? = nil, @ViewBuilder icon: () -> some View) -> some View {
        HStack(spacing: 8) {
            icon().frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                if let fraction { ProgressView(value: fraction).controlSize(.mini).padding(.top, 3) }
            }
        }
        .padding(.leading, 10).padding(.trailing, 26)
        .frame(width: 168, height: 64, alignment: .leading)
        .background(Color.tertiaryFill)
    }
}

// Marks a tile whose photo or video was edited.
private struct MacEditedBadge: View {
    var body: some View {
        Image(systemName: "pencil")
            .font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
            .frame(width: 16, height: 16)
            .background(.black.opacity(0.55), in: Circle())
            .padding(4)
            .accessibilityHidden(true)
    }
}

struct MacAttachmentDropHighlight: View {
    @Environment(\.appearance) private var appearance

    var body: some View {
        let tint = Color(platform: appearance.accent.tint)
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(tint, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
            .background(tint.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                Label("Drop to Attach", systemImage: "paperclip")
                    .font(.headline).foregroundStyle(tint)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
            }
            .padding(8)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

#if DEBUG
// Attachment tour steps go through the composer's own paths; `paste`, `import` and `copy-image` use a private
// pasteboard, never the user's.
@MainActor enum MacAttachmentTour {
    private static let pasteboard = NSPasteboard(name: NSPasteboard.Name("haus.tour.attachments"))

    static func step(_ step: String, _ argument: String, model: AppModel) {
        guard let textView = MacComposerTour.textView, let actions = textView.actions else { MacDebugHooks.log("tour \(step): no composer"); return }
        let state = MacComposerDrafts.state(account: model.accountID, chat: model.messagesLoadedFor ?? "")
        switch step {
        case "attach":
            // `photo`, `file`, `scan`, or a path the sandbox can read (inside the app's container).
            let attachments: MacComposerAttachments? = switch argument {
            case "photo": DemoArt.lakePhotoJPEG().map { .image($0, .jpeg) }
            case "file": sampleFile().map { .files([$0]) }
            case "scan": samplePDF().map { .pdf($0) }
            default: .files([URL(fileURLWithPath: argument)])
            }
            MacDebugHooks.log("tour attach \(argument): \(attachments.map { actions.attach($0) ? "taken" : "refused" } ?? "no sample")")
        case "paste", "import":
            pasteboard.clearContents()
            switch argument {
            case "photo": pasteboard.setData(DemoArt.lakePhotoJPEG(), forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))
            case "file": if let url = sampleFile() { pasteboard.writeObjects([url as NSURL]) }
            case "scan": pasteboard.setData(samplePDF(), forType: .pdf)
            default: pasteboard.setString(argument, forType: .string)
            }
            if step == "import" {
                // What Continuity Camera asks before it offers its items, then how it hands over what it took.
                let returnType = pasteboard.types?.first ?? .string
                let requestor = textView.validRequestor(forSendType: nil, returnType: returnType)
                MacDebugHooks.log("tour import \(argument): requestor \(requestor.map { "\(type(of: $0))" } ?? "none") for \(returnType.rawValue)")
                guard requestor != nil else { return }
            }
            MacDebugHooks.log("tour \(step) \(argument): read \(textView.readSelection(from: pasteboard)), draft \(textView.string.count) characters")
        case "drop":
            // `slow-photo`'s source takes two seconds to hand it over.
            let provider: NSItemProvider? = switch argument {
            case "photo", "slow-photo": DemoArt.lakePhotoJPEG().map { data in
                let provider = NSItemProvider()
                let delay: TimeInterval = argument == "slow-photo" ? 2 : 0
                provider.registerDataRepresentation(for: .jpeg) { load in
                    // The provider calls it once, from any thread.
                    nonisolated(unsafe) let load = load
                    DispatchQueue.global().asyncAfter(deadline: .now() + delay) { load(data, nil) }
                    return nil
                }
                return provider
            }
            case "file": sampleFile().map { NSItemProvider(object: $0 as NSURL) }
            case "scan": samplePDF().map { NSItemProvider(item: $0 as NSData, typeIdentifier: UTType.pdf.identifier) }
            default: nil
            }
            guard let provider else { MacDebugHooks.log("tour drop \(argument): no sample"); return }
            MacAttachmentIntake.add(MacAttachmentIntake.jobs(for: [provider], limit: model.attachmentLimit), to: state, model: model)
        case "save-over":
            // Save As… over an existing file, first from a source that cannot be read, then from the newest photo.
            let folder = FileManager.default.temporaryDirectory.appending(path: "SaveOver", directoryHint: .isDirectory)
            let destination = folder.appending(path: "Existing.jpg")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? Data("existing".utf8).write(to: destination)
            let missing = Result { try MacAttachmentActions.save(folder.appending(path: "missing.jpg"), to: destination) }
            let kept = (try? Data(contentsOf: destination)) == Data("existing".utf8)
            let photo = model.messages.last { $0.attachment?.mediaType.hasPrefix("image/") == true }.flatMap { model.attachmentFiles[$0.id] }
            let replaced = photo.map { photo in Result { try MacAttachmentActions.save(photo, to: destination) } }
            let matches = photo.flatMap { try? Data(contentsOf: $0) } == (try? Data(contentsOf: destination))
            MacDebugHooks.log("tour save-over: unreadable source \((try? missing.get()) == nil ? "failed" : "saved"), existing kept \(kept); photo \(replaced.map { (try? $0.get()) == nil ? "failed" : "saved" } ?? "none"), replaced \(matches)")
            try? FileManager.default.removeItem(at: folder)
        case "remove-attachment":
            if let index = Int(argument), state.tray.indices.contains(index) { MacAttachmentIntake.remove(state.tray[index].id, from: state) }
        case "copy-image":
            let message = argument == "newest" ? model.messages.last { $0.attachment?.mediaType.hasPrefix("image/") == true } : model.messages.first { $0.id == argument }
            guard let message, let url = model.attachmentFiles[message.id] else { MacDebugHooks.log("tour copy-image \(argument): no photo on disk"); return }
            let copied = MacAttachmentActions.copyImage(at: url, to: pasteboard)
            let name = message.attachment.map { MacAttachmentActions.fileName(for: TimelineAttachment(name: $0.name, mediaType: $0.mediaType, size: $0.size, width: $0.width, height: $0.height), at: url) } ?? "-"
            MacDebugHooks.log("tour copy-image \(message.id): \(copied), types \(pasteboard.types?.map(\.rawValue) ?? []), file name \(name)")
        default: break
        }
        MacDebugHooks.log("tray: \(state.tray.count) items, \(state.tray.filter { $0.prepared != nil }.count) ready, sending \(state.sending)")
    }

    private static func sampleFile() -> URL? {
        guard let data = samplePDF() else { return nil }
        let url = FileManager.default.temporaryDirectory.appending(path: "Itinerary.pdf")
        return (try? data.write(to: url)) == nil ? nil : url
    }

    private static func samplePDF() -> Data? {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return nil }
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 0.2, green: 0.45, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 60, y: 700, width: 475, height: 60))
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
}
#endif
