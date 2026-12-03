import ImageIO
import SwiftUI
import XMPPProtocol

struct MacComposerLinkPreviewCard: View {
    let state: ComposerLinkPreview.State
    var focus: FocusState<MacComposerControl?>.Binding
    let onRemove: () -> Void
    // Decoded once per card image, not on every composer render.
    @State private var thumbnail: CGImage?

    private var thumbnailData: Data? {
        guard case .ready(let content) = state else { return nil }
        return content.thumbnail
    }

    var body: some View {
        HStack(spacing: 10) {
            switch state {
            case .loading(let url):
                let host = LinkDetection.displayHost(for: url) ?? url.absoluteString
                ProgressView().controlSize(.small).frame(width: TimelineReply.thumbnailSide, height: TimelineReply.thumbnailSide)
                Text(host)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Loading link preview for \(host)")
            case .ready(let content):
                if content.thumbnail != nil {
                    Color.clear.frame(width: 40, height: 40)
                        .overlay { if let thumbnail { Image(decorative: thumbnail, scale: 1).resizable().scaledToFill() } }
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 1) {
                    if let title = content.title { Text(title).font(.callout.weight(.semibold)).lineLimit(2) }
                    if let summary = content.summary { Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    Text(content.host).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Link preview: " + [content.title, content.host].compactMap { $0 }.joined(separator: ", "))
            case .none:
                EmptyView()
            }
            Button(action: onRemove) {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused(focus, equals: .removeLinkPreview)
            .help("Remove Link Preview")
            .accessibilityLabel("Remove link preview")
            .accessibilityIdentifier("removeLinkPreview")
        }
        .padding(.leading, 8).padding(.trailing, 4).padding(.vertical, 6)
        .background(Color.tertiaryFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 8).padding(.top, 8)
        .accessibilityIdentifier("composerLinkPreview")
        .onChange(of: thumbnailData, initial: true) { _, data in
            thumbnail = data.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        }
    }
}
