import MessageStore
import SwiftUI

struct MacChatList: View {
    @Bindable var model: AppModel
    @Bindable var window: MacWindowState
    // A device not in here brings the card back.
    @State private var ownDevicesLater: Set<String> = []

    private var searchTerm: String { window.chatSearch.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var sortedChats: [ChatSummary] { ChatListOrder.sorted(model.chats) }

    private var visibleChats: [ChatSummary] {
        guard !searchTerm.isEmpty else { return sortedChats }
        return sortedChats.filter { $0.displayTitle.localizedCaseInsensitiveContains(searchTerm) || $0.id.localizedCaseInsensitiveContains(searchTerm) }
    }

    private var showsOwnDeviceReview: Bool {
        searchTerm.isEmpty && model.ownDeviceReview.contains { !ownDevicesLater.contains($0.id) }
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
            } else if searchTerm.isEmpty, !model.ownDeviceNotices.isEmpty {
                OwnDeviceNoticeCard(model: model) { window.reviewingOwnDevices = true }.modifier(ReviewCardRow())
            } else if searchTerm.isEmpty, model.asksAboutArchive {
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
                ContentUnavailableView.search(text: searchTerm)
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

struct MacNewChatSheet: View {
    @Bindable var model: AppModel
    let open: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var recipient = ""
    @State private var joiningGroup = false

    private var recipientTerm: String { recipient.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var suggestedChats: [ChatSummary] {
        let chats = model.chats.sorted { ($0.lastMessageAt ?? .distantPast) > ($1.lastMessageAt ?? .distantPast) }
        guard !recipientTerm.isEmpty else { return chats }
        return chats.filter { $0.displayTitle.localizedCaseInsensitiveContains(recipientTerm) || $0.id.localizedCaseInsensitiveContains(recipientTerm) }
    }

    private var offersNewAddress: Bool {
        recipientTerm.contains("@") && !model.chats.contains { $0.id.caseInsensitiveCompare(recipientTerm) == .orderedSame }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name or address", text: $recipient)
                        .autocorrectionDisabled()
                        .onSubmit(startChat)
                        .accessibilityIdentifier("newChatAddress")
                    if offersNewAddress {
                        Button("Start Chat with \(recipientTerm)", systemImage: "plus.message", action: startChat)
                            .accessibilityIdentifier("startChat")
                    }
                    NavigationLink("Join a Group by Address") {
                        GroupJoinView(model: model) { room in open(room) }
                    }
                    .disabled(!model.session.isReady)
                    .accessibilityIdentifier("newGroup")
                }
                if !suggestedChats.isEmpty {
                    Section("Suggested") {
                        ForEach(suggestedChats) { chat in
                            Button { open(chat.id) } label: {
                                HStack(spacing: 10) {
                                    ChatAvatar(key: chat.id, name: chat.displayTitle, image: model.avatar(for: chat.id), isGroup: model.isGroup(chat.id), size: 28)
                                    VStack(alignment: .leading) {
                                        Text(chat.displayTitle).lineLimit(1)
                                        Text(chat.id).font(.footnote).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("New Chat")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .frame(minWidth: 420, idealWidth: 460, minHeight: 420, idealHeight: 520)
    }

    private func startChat() {
        guard offersNewAddress else { return }
        let address = recipientTerm
        Task { if let chat = await model.createChat(address) { open(chat) } }
    }
}
