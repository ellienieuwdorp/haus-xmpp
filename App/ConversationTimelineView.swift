import SwiftUI

struct ConversationTimeline: UIViewControllerRepresentable {
    let messages: [TimelineMessage]
    var typing: TimelineTyping? = nil
    var history: (any TimelineHistory)? = nil
    var chatID = ""
    var loadingEarlier = false
    // UIKit only sees the navigation bar as safe area, so this adds the SwiftUI banners' height.
    var topBannerHeight: CGFloat = 0
    var composer: AnyView? = nil
    var onToggleStar: (String) -> Void
    var onRetryMessage: (String) -> Void = { _ in }
    var onReply: (String) -> Void = { _ in }
    var onReaction: (String, String) -> Void = { _, _ in }
    var onEdit: (String) -> Void = { _ in }
    var onUnsend: (String) -> Void = { _ in }
    var onReport: (String) -> Void = { _ in }
    var onOpenEncryption: () -> Void = {}
    var onDisplayed: (String) -> Void = { _ in }
    var onRestoreComposerFocus: () -> Void = {}
    var onReachTop: () -> Void = {}
    var onAttachmentDisplayed: (String) -> Void = { _ in }
    var onDownloadAttachment: (String) -> Void = { _ in }
    // Fires as a bubble comes on screen or is about to, never at insert time.
    var onLinkPreviewDisplayed: (String) -> Void = { _ in }
    var onShowQuote: () -> Void = {}
    var onOpenChat: (String) -> Void = { _ in }
    var onOpenGroup: (String) -> Bool = { _ in false }
    var attachmentKeyboard: AttachmentKeyboard? = nil
    var media: AppModel? = nil
    var covered = false
    var dialogs: MessageDialogs? = nil
    var unread: OpenChatUnread? = nil
    // Observed so the messages already on screen count as seen once reading starts again.
    var readingStarts = 0
    // Observed so a stored accent change re-renders visible bubbles.
    private var accent: String { AccentTheme.current.rawValue }

    func makeUIViewController(context: Context) -> ConversationTimelineController {
        ConversationTimelineController()
    }

    func updateUIViewController(_ controller: ConversationTimelineController, context: Context) {
        if controller.additionalSafeAreaInsets.top != topBannerHeight { controller.additionalSafeAreaInsets.top = topBannerHeight }
        controller.setComposer(composer)
        // Before the update: its snapshot displays cells, which report their files.
        controller.onAttachmentDisplayed = onAttachmentDisplayed
        controller.onDownloadAttachment = onDownloadAttachment
        controller.onLinkPreviewDisplayed = onLinkPreviewDisplayed
        controller.onOpenChat = onOpenChat
        controller.onOpenGroup = onOpenGroup
        controller.setChat(chatID, history: history, onShowQuote: onShowQuote)
        controller.media = media
        controller.uploads = media?.uploadProgress
        controller.unread = unread
        controller.update(messages: messages, typing: typing, loadingEarlier: loadingEarlier, accent: accent, onToggleStar: onToggleStar,
                          onRetryMessage: onRetryMessage, onReply: onReply, onReaction: onReaction, onEdit: onEdit, onUnsend: onUnsend,
                          onReport: onReport, onOpenEncryption: onOpenEncryption, onDisplayed: onDisplayed)
        controller.setCovered(covered)
        controller.placeDialogs(dialogs)
        controller.onRestoreComposerFocus = onRestoreComposerFocus
        controller.onReachTop = onReachTop
        controller.attachmentKeyboard = attachmentKeyboard
    }

    // Uninstalling the panel lets go of the composer's actions: they hold the composer state that owns the keyboard, so
    // the chat would otherwise never be freed.
    static func dismantleUIViewController(_ controller: ConversationTimelineController, coordinator: ()) {
        controller.attachmentKeyboard = nil
    }
}
