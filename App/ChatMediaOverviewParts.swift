import MessageStore
import QuickLook
import SwiftUI
#if os(iOS)
import SafariServices
import UIKit
typealias ChatMediaAnchorView = UIView
#else
import AppKit
typealias ChatMediaAnchorView = NSView
#endif

// The grid cells' views by message id, for a viewer's zoom transition to start from and return to. Only cells on
// screen are held, weakly.
@MainActor final class ChatMediaAnchors {
    private final class Entry { weak var view: ChatMediaAnchorView? }
    private var entries: [String: Entry] = [:]

    func view(for messageID: String) -> ChatMediaAnchorView? {
        guard let view = entries[messageID]?.view, view.window != nil else { return nil }
        return view
    }

    fileprivate func register(_ view: ChatMediaAnchorView, for messageID: String) {
        guard entries[messageID]?.view !== view else { return }
        entries = entries.filter { $0.value.view != nil }
        let entry = Entry()
        entry.view = view
        entries[messageID] = entry
    }

    fileprivate func unregister(_ view: ChatMediaAnchorView, for messageID: String) {
        if entries[messageID]?.view === view { entries[messageID] = nil }
    }
}

// An empty view the size of its cell, registered under the cell's message.
@MainActor private struct ChatMediaAnchor {
    let messageID: String
    let anchors: ChatMediaAnchors

    @MainActor final class Coordinator {
        var messageID: String?
        var anchors: ChatMediaAnchors?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private func update(_ view: ChatMediaAnchorView, _ coordinator: Coordinator) {
        if let previous = coordinator.messageID, previous != messageID { coordinator.anchors?.unregister(view, for: previous) }
        coordinator.messageID = messageID
        coordinator.anchors = anchors
        anchors.register(view, for: messageID)
    }

    private static func dismantle(_ view: ChatMediaAnchorView, _ coordinator: Coordinator) {
        if let messageID = coordinator.messageID { coordinator.anchors?.unregister(view, for: messageID) }
    }
}

#if os(iOS)
extension ChatMediaAnchor: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { update(view, context.coordinator) }
    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) { dismantle(view, coordinator) }
}
#else
extension ChatMediaAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { update(view, context.coordinator) }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { dismantle(view, coordinator) }
}
#endif

private extension View {
    @ViewBuilder func showInChatAction(_ show: ShowInChatAction?, _ item: ChatLibraryItem) -> some View {
        if let show { accessibilityAction(named: "Show in Chat") { show(item) } } else { self }
    }
}

struct ChatMediaCell: View {
    let item: ChatLibraryItem
    let file: URL?
    let action: ChatMediaAction
    let sender: String
    let anchors: ChatMediaAnchors
    let perform: () -> Void
    @State private var image: PlatformImage?
    @State private var seconds: TimeInterval?
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.showInChat) private var showInChat

    private var isVideo: Bool { item.attachment?.isVideo == true }

    var body: some View {
        let shown = image ?? file.flatMap(AttachmentThumbnails.cached(for:))
        let duration = seconds ?? file.flatMap(AttachmentThumbnails.cachedDuration(for:))
        return tile(shown, duration: duration)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(ChatMediaFormat.mediaLabel(isVideo: isVideo, seconds: duration, sender: sender,
                                                           day: ChatMediaFormat.day(item.sentAt, calendar: calendar, locale: locale, style: .long)))
            .accessibilityAddTraits([.isImage, .isButton])
            .accessibilityAction(named: action == .download ? "Download" : "Open", perform)
            .accessibilityAction(.default, perform)
            .accessibilityIdentifier("chatMedia.item." + item.id)
            .showInChatAction(showInChat, item)
            .contextMenu { menu }
            .task(id: file) { await load(file) }
    }

    private func tile(_ shown: PlatformImage?, duration: TimeInterval?) -> some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let shown {
                    Image(platformImage: shown).resizable().scaledToFill()
                } else {
                    Rectangle().fill(.fill.tertiary).overlay { placeholder }
                }
            }
            .overlay(alignment: .bottom) { if isVideo { videoBadge(duration) } }
            .clipped()
            .background { ChatMediaAnchor(messageID: item.id, anchors: anchors) }
            .contentShape(Rectangle())
            #if os(iOS)
            .onTapGesture(perform: perform)
            #else
            .focusable(interactions: .activate)
            .onTapGesture(perform: perform)
            .onKeyPress(keys: [.return, .space]) { _ in perform(); return .handled }
            #endif
    }

    @ViewBuilder private var placeholder: some View {
        switch action {
        case .wait: ProgressView()
        case .download: Image(systemName: "arrow.down.circle").font(.title2).foregroundStyle(.secondary)
        case .unavailable: Image(systemName: isVideo ? "video.slash" : "photo").font(.title3).foregroundStyle(.tertiary)
        case .open: EmptyView()
        }
    }

    private func videoBadge(_ duration: TimeInterval?) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "video.fill").imageScale(.small)
            Spacer(minLength: 0)
            if let duration { Text(MediaDuration.label(duration)).monospacedDigit() }
        }
        .font(.caption2.weight(.semibold))
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .foregroundStyle(.white)
        .padding(.horizontal, 5)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .background(LinearGradient(colors: [.black.opacity(0), .black.opacity(0.45)], startPoint: .top, endPoint: .bottom))
    }

    @ViewBuilder private var menu: some View {
        if let file { ShareLink(item: file) { Label("Share", systemImage: "square.and.arrow.up") } }
        if let showInChat { Button("Show in Chat", systemImage: "text.bubble") { showInChat(item) } }
    }

    private func load(_ file: URL?) async {
        guard let file, let mediaType = item.attachment?.mediaType else { image = nil; seconds = nil; return }
        // The shared cache keys a file by its path alone, so a smaller decode here would also be what the timeline shows.
        let decoded = await AttachmentThumbnails.image(for: file, mediaType: mediaType)
        guard !Task.isCancelled else { return }
        image = decoded
        if isVideo { seconds = await AttachmentThumbnails.duration(for: file, mediaType: mediaType) }
    }
}

struct ChatLinkRow: View {
    let model: AppModel
    let item: ChatLibraryItem
    let url: URL
    @Environment(\.showInChat) private var showInChat

    var body: some View {
        Button { ChatMediaPresentation.open(url) } label: {
            ChatLinkLabel(url: url, preview: model.linkPreview(for: url, in: item.message))
        }
        .buttonStyle(.plain)
        .listRowButton()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isLink)
        .accessibilityIdentifier("chatMedia.link." + url.absoluteString)
        .showInChatAction(showInChat, item)
        .contextMenu {
            Button("Copy Link", systemImage: "doc.on.doc") { PlatformPasteboard.copy(LinkOpening.copyText(for: url)) }
            ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
            if let showInChat { Button("Show in Chat", systemImage: "text.bubble") { showInChat(item) } }
        }
    }
}

private struct ChatLinkLabel: View {
    let url: URL
    let preview: TimelineLinkPreview?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let lines = ChatMediaFormat.linkLines(url, preview: preview)
        // At accessibility sizes the text needs the row's whole width.
        let large = typeSize.isAccessibilitySize
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            ChatLinkThumbnail(source: preview?.image)
            VStack(alignment: .leading, spacing: 2) {
                Text(lines.title).foregroundStyle(.primary).lineLimit(2)
                if let summary = lines.summary { Text(summary).font(.footnote).foregroundStyle(.secondary).lineLimit(large ? 3 : 1) }
                if let host = lines.host { Text(host).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }
}

// A preview's image, else a link tile. Decoded off the main thread and bounded, once per image.
private struct ChatLinkThumbnail: View {
    let source: TimelineLinkPreview.Image?
    @State private var image: PlatformImage?
    #if os(iOS)
    @ScaledMetric(relativeTo: .body) private var scaledSide: CGFloat = 56
    #else
    @ScaledMetric(relativeTo: .body) private var scaledSide: CGFloat = 44
    #endif

    // NSCache is thread-safe; the annotation only tells the compiler so.
    nonisolated(unsafe) private static let decoded = NSCache<NSString, PlatformImage>()

    var body: some View {
        let side = min(scaledSide, 80)
        Group {
            if let source, let image = image ?? Self.decoded.object(forKey: source.cacheKey as NSString) {
                Image(platformImage: image).resizable().scaledToFill()
                    .accessibilityIgnoresInvertColors()
            } else {
                Rectangle().fill(.tint)
                    .overlay { Image(systemName: "link").font(.title3).foregroundStyle(.white) }
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityHidden(true)
        .task(id: source) { image = await Self.decode(source) }
    }

    // Wide enough for a wide image to fill the square at 3x.
    private static func decode(_ source: TimelineLinkPreview.Image?) async -> PlatformImage? {
        guard let source else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> PlatformImage? in
            let key = source.cacheKey as NSString
            if let hit = decoded.object(forKey: key) { return hit }
            guard let image = source.thumbnail(maxPixelSize: 400).map(PlatformImage.init(cgImage:)) else { return nil }
            decoded.setObject(image, forKey: key)
            return image
        }.value
    }
}

struct ChatDocumentRow: View {
    let item: ChatLibraryItem
    let file: URL?
    let action: ChatMediaAction
    let sender: String
    let perform: () -> Void
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.showInChat) private var showInChat

    var body: some View {
        let name = item.attachment?.name ?? ""
        Button(action: perform) {
            HStack(spacing: 12) {
                DetailsIconTile(systemName: ChatMediaFormat.documentSymbol(mediaType: item.attachment?.mediaType ?? "", name: name))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name.isEmpty ? "File" : name).foregroundStyle(.primary).lineLimit(2).truncationMode(.middle)
                    Text(ChatMediaFormat.documentDetail(size: item.attachment?.size ?? 0, sender: sender, date: item.sentAt,
                                                        calendar: calendar, locale: locale))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                trailing
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowButton()
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: action == .download ? "Download" : "Open", perform)
        .accessibilityIdentifier("chatMedia.doc." + item.id)
        .showInChatAction(showInChat, item)
        .contextMenu {
            if let file { ShareLink(item: file) { Label("Share", systemImage: "square.and.arrow.up") } }
            if let showInChat { Button("Show in Chat", systemImage: "text.bubble") { showInChat(item) } }
        }
    }

    @ViewBuilder private var trailing: some View {
        switch action {
        case .wait: ProgressView().controlSize(.small).accessibilityLabel("Downloading")
        case .download: Image(systemName: "arrow.down.circle").foregroundStyle(.tint).accessibilityLabel("Not downloaded")
        case .open, .unavailable: EmptyView()
        }
    }
}

struct ChatMediaMonthHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.secondary)
            .textCase(nil)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 14)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }
}

struct ChatMediaProgressRow: View {
    let state: ChatMediaListState
    @Environment(\.chatMediaTabShown) private var shown
    // Read from the scroll view: the grid's stack builds the row at once, however far below the screen it is.
    @State private var inSight = false

    var body: some View {
        let loads = shown && inSight
        ProgressView()
            .frame(maxWidth: .infinity, minHeight: 44)
            .accessibilityLabel("Loading")
            .onScrollVisibilityChange(threshold: 0.01) { inSight = $0 }
            .task(id: loads ? state.library.items.count : -1) { if loads { await state.loadOlder() } }
    }
}

struct ChatMediaEmptyLine: View {
    let text: String

    var body: some View {
        Text(text).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
            .accessibilityIdentifier("chatMedia.empty")
    }
}

@MainActor enum ChatMediaPresentation {
    // Links follow the in-app browser or Safari setting, as a tap in a message does.
    static func open(_ url: URL) {
        #if os(iOS)
        switch LinkOpening.destination(for: url, inAppBrowser: !LinkSettings.shared.openInSafari) {
        case .web(let page, inApp: true):
            let browser = SFSafariViewController(url: page)
            browser.dismissButtonStyle = .close
            topController()?.present(browser, animated: true)
        case .web(let page, inApp: false), .map(let page):
            UIApplication.shared.open(page)
        default:
            break
        }
        #else
        if case .web(let page, _) = LinkOpening.destination(for: url, inAppBrowser: false) { NSWorkspace.shared.open(page) }
        #endif
    }

    #if os(iOS)
    // As a file opens from a message: Quick Look without Markup.
    static func preview(_ file: URL, title: String?, source: PreviewSource) {
        guard let top = topController() else { return }
        source.item = .init(url: file, title: title)
        let viewer = QLPreviewController()
        viewer.dataSource = source
        viewer.delegate = source
        top.present(viewer, animated: true)
    }

    private static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard var top = scene?.keyWindow?.rootViewController ?? scene?.windows.first?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }
    #endif
}
