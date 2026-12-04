import SwiftUI

// Under the pages, from the top: the video's trim strip, the other items, the tools, and the caption with Send.
struct MediaApprovalBar: View {
    let model: MediaApprovalModel
    @Binding var typing: Bool
    let open: (MediaApprovalModel.Tool) -> Void
    @Environment(\.verticalSizeClass) private var height

    var body: some View {
        VStack(spacing: 12) {
            if !typing {
                if let video = model.video {
                    MediaTrimBar(session: video.session, player: video.player) { model.trimmed() }
                        .id(ObjectIdentifier(video.session))
                }
                // Side by side on a phone held sideways, where height is short.
                let row = height == .compact ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 12))
                row {
                    if model.items.count > 1 { MediaApprovalRail(model: model) }
                    tools
                }
                .padding(.trailing, height == .compact && model.items.count > 1 ? 16 : 0)
            }
            MediaCaption(model: model, typing: $typing)
        }
        .padding(.bottom, 8)
    }

    @ViewBuilder private var tools: some View {
        if model.photo != nil || model.canAdd {
            HStack(spacing: 0) {
                if model.photo != nil {
                    MediaToolButton(title: "Crop and rotate", systemImage: "crop.rotate") { open(.crop) }.accessibilityIdentifier("editorCropTool")
                    MediaToolButton(title: "Draw", systemImage: "pencil.tip") { open(.draw) }.accessibilityIdentifier("editorDrawTool")
                }
                if model.canAdd {
                    MediaToolButton(title: "Add photos and videos", systemImage: "plus.rectangle.on.rectangle") { model.addMore() }
                        .accessibilityIdentifier("approvalAdd")
                }
            }
            .padding(.horizontal, 6)
            .glassEffect(.regular, in: Capsule())
        } else if model.page?.id != model.focus {
            // Most pages are photos: their tools' room is kept while they load.
            MediaToolIcon(systemImage: "crop.rotate").hidden()
        }
    }
}

// The strip under the length of the selection and what it would send. A drag shows its own time there instead.
private struct MediaTrimBar: View {
    let session: VideoEditSession
    let player: TrimPlayer
    let onTrim: () -> Void
    @State private var dragging = false

    var body: some View {
        VStack(spacing: 6) {
            Text("\(MediaDuration.label(session.seconds)) · \(session.estimate.label(seconds: session.seconds))")
                .font(.footnote.monospacedDigit()).foregroundStyle(.white.opacity(0.8))
                .opacity(dragging ? 0 : 1)
                .accessibilityIdentifier("trimSummary")
            TrimStrip(session: session, player: player, onTrim: onTrim) { dragging = $0 }
                .padding(.horizontal, 16)
        }
    }
}

private struct MediaApprovalRail: View {
    let model: MediaApprovalModel
    private static let side: CGFloat = 44

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in tile(item, index: index).id(item.id) }
                }
                .padding(.horizontal, 16)
                .containerRelativeFrame(.horizontal) { width, _ in max(width, CGFloat(model.items.count) * (Self.side + 6) + 26) }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: model.focus) { _, focus in withAnimation { reader.scrollTo(focus) } }
        }
        .frame(height: Self.side)
        .accessibilityIdentifier("approvalRail")
    }

    private func tile(_ item: MediaApprovalItem, index: Int) -> some View {
        let focused = model.focus == item.id
        let label = "Item \(index + 1) of \(model.items.count)"
        return Button { if focused { model.remove(item.id) } else { withAnimation { model.focus = item.id } } } label: {
            Color(white: 0.2)
                .overlay {
                    if let preview = model.previews[item.id] { Image(uiImage: preview).resizable().scaledToFill() }
                    else if item.assetIdentifier == nil { Image(systemName: "doc.fill").font(.system(size: 17)).foregroundStyle(.white) }
                }
                .overlay { if focused { ZStack { Color.black.opacity(0.45); Image(systemName: "trash").font(.system(size: 17)).foregroundStyle(.white) } } }
                .frame(width: Self.side, height: Self.side)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay { if focused { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white, lineWidth: 2) } }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(focused ? "Remove \(label.lowercased())" : label)
        .accessibilityAddTraits(focused ? .isSelected : [])
        .accessibilityIdentifier(focused ? "approvalRemove" : "approvalTile")
    }
}
