import AppKit
import SwiftUI

// The cell hosts this at its record's `extrasFrame` and the measurer sizes the same view (`MacExtrasSizer`), so the
// two agree.
struct MacBubbleExtrasContent: View {
    let message: TimelineMessage
    let accent: AccentTheme
    // The record's content width, which a photo or video fills to the bubble's frame.
    let contentWidth: CGFloat
    let openAttachment: () -> Void
    let openQuote: (String) -> Void
    let menu: (URL?) -> MacMessageMenuContent

    private var textColor: Color { message.isOutgoing ? Color(platform: accent.bubbleText) : .primary }
    private var metaColor: Color { message.isOutgoing ? Color(platform: accent.bubbleText.withAlphaComponent(0.85)) : .secondary }
    private var panelFill: Color { Color(platform: accent.panelFill(outgoing: message.isOutgoing)) }

    @MainActor static func sizing(_ message: TimelineMessage, contentWidth: CGFloat) -> MacBubbleExtrasContent {
        MacBubbleExtrasContent(message: message, accent: .current, contentWidth: contentWidth, openAttachment: {}, openQuote: { _ in }, menu: { link in
            MacMessageMenuContent(menu: MacMessageMenu(message: message, link: link), perform: { _, _ in }, react: { _ in }, moreReactions: {})
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MacTimelineMetrics.partSpacing) {
            if let reply = message.reply {
                HStack(spacing: 8) {
                    // At most 230 pt wide of its own, as on the iPhone, so a long quote never widens a short reply.
                    IdealWidthLimit(limit: 230) {
                        VStack(alignment: .leading, spacing: 1) {
                            if !reply.author.isEmpty { Text(reply.author).font(.caption.weight(.semibold)).lineLimit(1) }
                            Text(reply.body).font(.caption).lineLimit(2)
                        }
                    }
                    .foregroundStyle(textColor.opacity(0.9))
                    .padding(.leading, 8)
                    .overlay(alignment: .leading) { Capsule().fill(textColor.opacity(0.5)).frame(width: 2) }
                    if let still = reply.thumbnail {
                        Spacer(minLength: 0)
                        MacQuoteStill(attachment: still, tint: metaColor)
                    }
                }
                // A click on the quote shows the quoted message, paging it in when it is older than the loaded window.
                .contentShape(Rectangle())
                .onTapGesture { if let id = reply.messageID { openQuote(id) } }
                .pointerStyle(.link)
                .help("Show the quoted message")
                .contextMenu { menu(nil) }
            }
            if let attachment = message.attachment {
                Button(action: openAttachment) {
                    if attachment.showsPreview {
                        MacMediaPreview(attachment: attachment, tint: metaColor, width: contentWidth + 2 * MacMediaPreview.edge,
                                        belowQuote: message.reply != nil)
                            // Framed by the bubble colour, as on the iPhone: 3 pt to the bubble's edges.
                            .padding(.horizontal, -MacMediaPreview.edge)
                            .padding(.top, message.reply == nil ? -MacMediaPreview.top : 0)
                    } else {
                        fileChip(attachment)
                    }
                }
                .buttonStyle(.plain)
                // Not a stop of its own in the window's keyboard focus: the keyboard opens the file from the message's
                // menu.
                .focusable(false)
                .modifier(MacAttachmentDragSource(attachment: attachment))
                .help(attachment.localURL == nil ? attachment.downloadDetail : "Open in Quick Look")
                .contextMenu { menu(nil) }
            }
            if let preview = message.linkPreview {
                MacLinkPreviewCard(preview: preview, fill: panelFill, textColor: textColor, metaColor: metaColor)
                    .contextMenu { menu(preview.url) }
                    .padding(.horizontal, -MacLinkPreviewCard.overhang)
            }
        }
    }

    // No wider of its own than the 240 pt bubble a file chip gets, as on the iPhone.
    private func fileChip(_ attachment: TimelineAttachment) -> some View {
        IdealWidthLimit(limit: MacTimelineMetrics.fileChipContentWidth) {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(attachment.name.isEmpty ? attachment.kindLabel : attachment.name).foregroundStyle(textColor)
                        .lineLimit(2).truncationMode(.middle)
                    Text(attachment.localURL == nil ? attachment.downloadDetail
                         : attachment.size > 0 ? ByteCountFormatter.string(fromByteCount: Int64(attachment.size), countStyle: .file) : attachment.mediaType)
                        .font(.caption).foregroundStyle(metaColor).lineLimit(1)
                }
            } icon: {
                Image(systemName: "doc").foregroundStyle(textColor)
            }
            .font(.callout)
        }
    }
}

// At its ideal width, the nil proposal `.fixedSize()` makes for `MacExtrasSizer.ideal`, its content is no wider than
// `limit`. Any other proposal passes through, so the content still fills the bubble and stacks probing with an infinite
// width see it grow.
private struct IdealWidthLimit: Layout {
    let limit: CGFloat

    private func proposal(_ proposal: ProposedViewSize, _ subview: LayoutSubview) -> ProposedViewSize {
        guard proposal.width == nil else { return proposal }
        return ProposedViewSize(width: min(limit, subview.sizeThatFits(.unspecified).width), height: proposal.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        return subview.sizeThatFits(self.proposal(proposal, subview))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews { subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }
}

// Readable from the measuring queue. Held per message only while its extras stay the same, not per revision:
// revisions are a table's own and start over when a chat opens again.
final class MacExtrasSizes: @unchecked Sendable {
    static let shared = MacExtrasSizes()

    // Without the card's image, whose stored aspect sizes it.
    struct Content: Equatable, Sendable {
        let reply: TimelineReply?
        let attachment: TimelineAttachment?
        let linkPreview: TimelineLinkPreview?

        init(_ message: TimelineMessage) {
            reply = message.reply
            attachment = message.attachment
            var preview = message.linkPreview
            preview?.image = nil
            linkPreview = preview
        }
    }

    private struct Entry {
        var content: Content
        var ideal: CGFloat?
        var heights: [CGFloat: CGFloat]
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func ideal(_ id: String, content: Content) -> CGFloat? {
        lock.withLock { entries[id].flatMap { $0.content == content ? $0.ideal : nil } }
    }

    func height(_ id: String, content: Content, width: CGFloat) -> CGFloat? {
        lock.withLock { entries[id].flatMap { $0.content == content ? $0.heights[width] : nil } }
    }

    func store(_ id: String, content: Content, ideal: CGFloat) {
        lock.withLock {
            if entries[id]?.content != content { entries[id] = Entry(content: content, ideal: nil, heights: [:]) }
            entries[id]?.ideal = ideal
        }
    }

    func store(_ id: String, content: Content, width: CGFloat, height: CGFloat) {
        lock.withLock {
            if entries[id]?.content != content { entries[id] = Entry(content: content, ideal: nil, heights: [:]) }
            entries[id]?.heights[width] = height
        }
    }
}

// One hosting controller, its root swapped for each.
@MainActor final class MacExtrasSizer {
    private let host = NSHostingController(rootView: AnyView(EmptyView()))

    init() { host.sizingOptions = [] }

    func ideal(_ message: TimelineMessage, content: MacExtrasSizes.Content) -> CGFloat {
        if let ideal = MacExtrasSizes.shared.ideal(message.id, content: content) { return ideal }
        // Rows with a photo, a video or a link card take the fixed preview width and are never sized here.
        host.rootView = AnyView(MacBubbleExtrasContent.sizing(message, contentWidth: MacTimelineMetrics.previewContentWidth).fixedSize())
        let ideal = ceil(host.sizeThatFits(in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)).width)
        MacExtrasSizes.shared.store(message.id, content: content, ideal: ideal)
        return ideal
    }

    func height(_ message: TimelineMessage, content: MacExtrasSizes.Content, width: CGFloat) -> CGFloat {
        if let height = MacExtrasSizes.shared.height(message.id, content: content, width: width) { return height }
        #if DEBUG
        MacPerfProbe.count("extras.measure")
        #endif
        host.rootView = AnyView(MacBubbleExtrasContent.sizing(message, contentWidth: width).frame(width: width))
        let height = ceil(host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        MacExtrasSizes.shared.store(message.id, content: content, width: width, height: height)
        return height
    }
}

// The row's VoiceOver element speaks for all of it.
struct MacBubbleExtras: View {
    let content: MacBubbleExtrasContent
    let contentWidth: CGFloat
    let openLink: (URL) -> Void

    var body: some View {
        content
            // A reused cell hosts another message's: nothing it decoded or held for the last one carries over.
            .id(content.message.id)
            .frame(width: contentWidth, alignment: .leading)
            .padding(.horizontal, MacTimelineMetrics.bubblePaddingH)
            .padding(.top, MacTimelineMetrics.bubbleTop)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .environment(\.openURL, OpenURLAction { url in
                openLink(url)
                return .handled
            })
            .accessibilityHidden(true)
    }
}

// Sized as on the iPhone, narrower only where the bubble cap is; until the file is here the frame keeps that size and
// says where the download stands.
struct MacMediaPreview: View {
    let attachment: TimelineAttachment
    let tint: Color
    let width: CGFloat
    let belowQuote: Bool
    @State private var image: NSImage?

    // Inside the 280 pt bubble's frame.
    nonisolated static let widest: CGFloat = 280 - 2 * BubbleInsetCorners.mediaFrame
    // From the bubble's content edge to its outer edge, less the frame.
    nonisolated static let edge = MacTimelineMetrics.bubblePaddingH - BubbleInsetCorners.mediaFrame
    nonisolated static let top = MacTimelineMetrics.bubbleTop - BubbleInsetCorners.mediaFrame

    nonisolated static func height(for attachment: TimelineAttachment, width: CGFloat) -> CGFloat {
        min(334, max(114, (width / attachment.aspectRatio).rounded()))
    }

    init(attachment: TimelineAttachment, tint: Color, width: CGFloat, belowQuote: Bool) {
        self.attachment = attachment
        self.tint = tint
        self.width = width
        self.belowQuote = belowQuote
        // A still decoded before shows in the first frame, so a row that comes back never blinks.
        _image = State(initialValue: attachment.localURL.flatMap(AttachmentThumbnails.cached(for:)))
    }

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
                if attachment.isVideo {
                    Image(systemName: "play.circle.fill").font(.system(size: 40)).foregroundStyle(.white).shadow(radius: 4)
                }
            } else if attachment.localURL == nil, attachment.download != .loading {
                VStack(spacing: 6) {
                    Image(systemName: attachment.download == .failed ? "arrow.clockwise.circle"
                          : attachment.download == .mismatch || attachment.download == .tooLarge ? "exclamationmark.circle" : "arrow.down.circle")
                        .font(.title)
                    Text(attachment.downloadDetail).font(.caption).multilineTextAlignment(.center)
                }
                .foregroundStyle(tint)
                .padding(8)
            } else if attachment.localURL == nil {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: attachment.isVideo ? "video" : "photo").font(.title).foregroundStyle(tint)
            }
        }
        .frame(width: width, height: Self.height(for: attachment, width: width))
        .clipShape(shape)
        .contentShape(Rectangle())
        .task(id: attachment.localURL) {
            guard image == nil, let url = attachment.localURL else { return }
            let decoded = await AttachmentThumbnails.image(for: url, mediaType: attachment.mediaType)
            if !Task.isCancelled { image = decoded }
        }
    }

    private var shape: UnevenRoundedRectangle {
        let radii = BubbleInsetCorners.media(bubbleRadius: MacTimelineMetrics.cornerRadius, belowQuote: belowQuote)
        return UnevenRoundedRectangle(topLeadingRadius: radii.top, bottomLeadingRadius: radii.bottom, bottomTrailingRadius: radii.bottom,
                                      topTrailingRadius: radii.top, style: .continuous)
    }
}

// Its slot is there from the first frame, so the quote never widens when the file arrives.
struct MacQuoteStill: View {
    let attachment: TimelineAttachment
    let tint: Color
    @State private var image: NSImage?

    init(attachment: TimelineAttachment, tint: Color) {
        self.attachment = attachment
        self.tint = tint
        _image = State(initialValue: attachment.localURL.flatMap(AttachmentThumbnails.cached(for:)))
    }

    var body: some View {
        ZStack {
            Rectangle().fill(tint.opacity(0.2))
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: attachment.isVideo ? "video" : "photo").font(.caption).foregroundStyle(tint)
            }
        }
        .frame(width: TimelineReply.thumbnailSide, height: TimelineReply.thumbnailSide)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityHidden(true)
        .task(id: attachment.localURL) {
            guard image == nil, let url = attachment.localURL else { return }
            let decoded = await AttachmentThumbnails.image(for: url, mediaType: attachment.mediaType)
            if !Task.isCancelled { image = decoded }
        }
    }
}

struct MacTypingRow: View {
    let typing: TimelineTyping

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let author = typing.author {
                Text(author).font(.caption.weight(.semibold))
                    .foregroundStyle(Color(platform: AvatarPalette.color(for: typing.colorKey)))
                    .padding(.leading, 12)
            }
            Image(systemName: "ellipsis")
                .font(.body.weight(.bold)).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Color.tertiaryFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .symbolEffect(.variableColor.iterative, options: .repeating)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
        .padding(.horizontal, MacTimelineMetrics.sidePadding)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(typing.accessibilityLabel)
    }
}

struct MacLoadingEarlierRow: View {
    static let label = "Loading earlier messages"

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(Self.label + "…").font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.label)
    }
}
