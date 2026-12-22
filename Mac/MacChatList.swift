import MessageStore
import SwiftUI

struct MacChatList: View {
    @Bindable var model: AppModel
    @Bindable var window: MacWindowState
    // A device not in here brings the card back.
    @State private var ownDevicesLater: Set<String> = []

    private var query: ChatSearch { ChatSearch(window.chatSearch) }
    private var visibleChats: [ChatSummary] { query.chats(in: model.chats) }

    private var showsOwnDeviceReview: Bool {
        query.term.isEmpty && model.ownDeviceReview.contains { !ownDevicesLater.contains($0.id) }
    }

    private var listCaption: String? {
        if model.isDemo { return DemoSamples.forScreenshots ? nil : "Sample conversations" }
        #if DEBUG
        if model.isLabAccount { return "Local development lab" }
        #endif
        return nil
    }

    var body: some View {
        List(selection: $window.selection) {
            if window.chatSearch.isEmpty, model.showsSignInPaused {
                SignInPausedCard(model: model).modifier(ReviewCardRow())
            }
            // Account-level, so it sits above every chat: one decision here reaches all of them.
            if showsOwnDeviceReview {
                OwnDeviceReviewCard(candidates: model.ownDeviceReview,
                                    review: { window.reviewingOwnDevices = true },
                                    later: { withAnimation { ownDevicesLater.formUnion(model.ownDeviceReview.map(\.id)) } })
                    .modifier(ReviewCardRow())
            } else if query.term.isEmpty, model.asksAboutArchive {
                ArchiveConsentCard(model: model).modifier(ReviewCardRow())
            }
            ForEach(visibleChats) { chat in
                ChatRow(chat: chat, isGroup: model.isGroup(chat.id), avatar: model.avatar(for: chat.id), typing: model.typingNames(in: chat.id), avatarSize: 40,
                        isBlocked: model.isBlocked(chat.id))
                    .padding(.vertical, 4)
                    .padding(.horizontal, 8)
                    .listRowSeparator(.hidden)
                    .tag(chat.id)
                    .task(id: "\(chat.id)|\(model.session.isReady)") { await model.loadAvatar(for: chat.id) }
                    .onAppear { model.chatRowAppeared(chat.id) }
                    .onDisappear { model.chatRowDisappeared(chat.id) }
                    .accessibilityValue([chat.isPinned ? "Pinned" : nil, chat.notification.isMuted() ? "Muted" : nil].compactMap { $0 }.joined(separator: ", "))
                    .accessibilityIdentifier("chat.\(chat.id)")
                    .contextMenu {
                        MacChatActionsMenu(actions: MacChatActions(chat: chat, model: model, window: window), placement: .contextMenu,
                                           markAllRead: model.markAllReadAction)
                    }
            }
        }
        // The plain style's selection spans the sidebar; the sidebar style's is inset.
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .overlay {
            if model.chats.isEmpty {
                // As on the iPhone: quiet until storage has been read, so a signed-in launch never flashes "no chats".
                if model.hasLoadedChats {
                    ContentUnavailableView("No Chats", systemImage: "bubble.left.and.bubble.right")
                }
            } else if visibleChats.isEmpty {
                ContentUnavailableView.search(text: query.term)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let listCaption, !model.chats.isEmpty {
                Text(listCaption)
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 6).padding(.bottom, 10)
            }
        }
    }
}
