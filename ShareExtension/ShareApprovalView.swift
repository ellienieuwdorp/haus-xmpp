import MessagingCore
import QuickLookThumbnailing
import SwiftUI

// What is sent, filling the step: the message being written, or the files with a caption under them. The iPhone shows
// photos and videos in `ShareMediaView` instead.
struct ShareApprovalView: View {
    @Bindable var model: ShareModel
    // Nil when there are chats to go back to.
    let cancel: (() -> Void)?
    @FocusState private var typing: Bool

    private var tooLong: Bool { model.text.utf8.count > OutgoingEnqueue.maximumTextBytes }

    var body: some View {
        Group {
            if model.files.isEmpty { message } else { ShareFiles(model: model) { typing = true } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaBar(edge: .bottom) { bars }
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let cancel {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel).keyboardShortcut(.cancelAction) }
            }
        }
        .onAppear {
            if model.files.isEmpty { typing = true }
            if model.notice == nil { model.notice = ShareCopy.leftOut(skipped: model.leftOut.skipped, unreadable: model.leftOut.unreadable) }
        }
        .alert(model.notice ?? "", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("OK", role: .cancel) { model.notice = nil }
        }
    }

    private var title: String {
        guard model.files.count < 2 else { return "\(model.files.count) Files" }
        return switch model.files.first?.kind {
        case .image: "Photo"
        case .video: "Video"
        case .file: "File"
        case .link, .text, nil: "Message"
        }
    }

    private var message: some View {
        TextEditor(text: $model.text)
            .font(.body)
            .scrollContentBackground(.hidden)
            .focused($typing)
            .padding(12)
            .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .padding(.horizontal, 12).padding(.top, 12)
            .accessibilityLabel("Message")
            .accessibilityIdentifier("shareText")
    }

    private var bars: some View {
        VStack(spacing: 4) {
            if !model.files.isEmpty {
                TextField("Add a caption…", text: $model.text, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.plain)
                    .focused($typing)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .padding(.horizontal, 12)
                    .accessibilityLabel("Caption")
                    .accessibilityIdentifier("shareText")
            }
            ShareBar(chats: model.selectedChats, note: tooLong ? "This message is too long to send." : nil) {
                Button { model.send() } label: { Image(systemName: "arrow.up").font(.system(size: 18, weight: .bold)) }
                    .buttonStyle(CircularGlassButtonStyle(diameter: 44))
                    .disabled(!model.canSend)
                    .accessibilityLabel("Send")
                    .accessibilityIdentifier("shareSend")
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
    }
}

private struct ShareFiles: View {
    let model: ShareModel
    // Nothing to look at, so the caption is next.
    let onPlain: () -> Void

    var body: some View {
        if let file = model.files.first, model.files.count == 1 {
            ShareFilePreview(item: file, large: true, onPlain: onPlain).padding(24)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 16)], spacing: 16) {
                    ForEach(model.files) { item in
                        ShareFilePreview(item: item, large: false) {}
                            .frame(height: 170)
                            .overlay(alignment: .topTrailing) { remove(item) }
                    }
                }
                .padding(16)
            }
        }
    }

    private func remove(_ item: SharedItem) -> some View {
        Button { model.remove(item) } label: {
            Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                .frame(width: 24, height: 24)
                .glassEffect(.regular, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove \(item.name)")
    }
}

private struct ShareFilePreview: View {
    let item: SharedItem
    let large: Bool
    let onPlain: () -> Void
    @State private var preview: CGImage?
    @State private var plain = false

    var body: some View {
        VStack(spacing: 10) {
            if let preview {
                Image(decorative: preview, scale: 1).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay { if item.kind == .video { play } }
                    .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
                    .frame(maxHeight: .infinity)
            } else if plain {
                Image(systemName: "doc.fill").font(.system(size: 52)).foregroundStyle(.tint)
            }
            VStack(spacing: 2) {
                Text(item.name).font(large ? .headline : .footnote).lineLimit(large ? 2 : 1).truncationMode(.middle)
                if let size = item.size {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
        }
        .accessibilityElement(children: .combine)
        .task(id: item.id) {
            guard let file = item.file else { return }
            preview = await Self.preview(of: file, side: large ? 480 : 170)
            plain = preview == nil
            if plain { onPlain() }
        }
    }

    private var play: some View {
        Image(systemName: "play.fill").font(.title2).foregroundStyle(.white)
            .frame(width: 52, height: 52)
            .background(.black.opacity(0.45), in: Circle())
    }

    // Drawn by the system outside this process; nil for a type it has no preview for.
    private nonisolated static func preview(of file: URL, side: CGFloat) async -> CGImage? {
        let request = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: side, height: side), scale: 2, representationTypes: .thumbnail)
        return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
    }
}
