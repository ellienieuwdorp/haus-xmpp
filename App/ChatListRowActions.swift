import MessageStore
import SwiftUI

struct ChatRowSwipes: ViewModifier {
    @Bindable var model: AppModel
    let chat: ChatSummary
    @Binding var muting: String?

    func body(content: Content) -> some View {
        content.swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if chat.unreadCount > 0 {
                Button("Read", systemImage: "envelope.open") {
                    Task {
                        try? await Task.sleep(for: pinCommitDelay)
                        guard !Task.isCancelled else { return }
                        await model.markChatRead(chat.id)
                    }
                }.tint(.gray)
            }
            Button(chat.isPinned ? "Unpin" : "Pin", systemImage: chat.isPinned ? "pin.slash" : "pin") {
                Task {
                    // Changing the list while the swipe action closes animates the still-open cell.
                    try? await Task.sleep(for: pinCommitDelay)
                    guard !Task.isCancelled else { return }
                    await model.togglePin(chat)
                }
            }.tint(Color(uiColor: AccentTheme.current.tint))
            // One neutral tint for both states, so it never reads as a second pin beside the accent.
            if chat.notification.isMuted() {
                Button("Unmute", systemImage: "bell") {
                    Task {
                        try? await Task.sleep(for: pinCommitDelay)
                        guard !Task.isCancelled else { return }
                        await model.unmuteChat(chat.id)
                    }
                }.tint(Color(.systemGray))
            } else if !chat.isNoteToSelf {
                Button("Mute", systemImage: "bell.slash") { muting = chat.id }.tint(Color(.systemGray))
            }
        }
    }
}

// Must outlast the swipe action's close (~0.30 s on iOS 26.5 plus the highlight fade); not below 300 ms.
private let pinCommitDelay: Duration = .milliseconds(350)

extension ChatSummary {
    // With the pin state, List fades a pinned row in place; a real move slides it under its siblings (iOS 26.5, 27).
    var listIdentity: String { "\(id)|\(isPinned ? 1 : 0)" }
}
