import SwiftUI

// New Chat on iPhone: an address field, Join a Group, then Note to Self and the existing chats as suggestions.
struct NewChatSheet: View {
    @Bindable var model: AppModel
    @Binding var detent: PresentationDetent
    let cancel: () -> Void
    let open: (String) -> Void
    @State private var recipient = ""

    private var recipientTerm: String { recipient.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var suggestedChats: [ChatSummary] {
        let chats = ChatListOrder.sorted(model.chats).filter { !$0.isNoteToSelf }
        guard !recipientTerm.isEmpty else { return chats }
        return chats.filter { $0.matches(recipientTerm, accountID: model.accountID) }
    }

    private var offersNewAddress: Bool {
        recipientTerm.contains("@") && !model.chats.contains { $0.id.caseInsensitiveCompare(recipientTerm) == .orderedSame }
            && !NoteToSelf.isOwnAddress(recipientTerm, accountID: model.accountID)
    }

    private var offersNoteToSelf: Bool { model.offersNoteToSelf && NoteToSelf.matches(recipientTerm, accountID: model.accountID) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "at").foregroundStyle(.secondary)
                        TextField("Name or address", text: $recipient)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .keyboardType(.emailAddress)
                            .accessibilityIdentifier("newChatAddress")
                    }
                    if offersNewAddress { startChatRow }
                }
                Section { joinGroupRow }
                if offersNoteToSelf || !suggestedChats.isEmpty {
                    Section("Suggested") {
                        if offersNoteToSelf {
                            NoteToSelfSuggestion(avatarSize: 40) { Task { if let chat = await model.openNoteToSelf() { open(chat) } } }
                        }
                        ForEach(suggestedChats) { chat in suggestion(chat) }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("New Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        // Pinned so the sheet doesn't switch from glass to opaque when it reaches the top.
        .presentationBackground(Color(.systemGroupedBackground))
    }

    private var startChatRow: some View {
        Button {
            let address = recipientTerm
            Task { if let chat = await model.createChat(address) { open(chat) } }
        } label: {
            Label {
                Text("Start chat with \(recipientTerm)").foregroundStyle(.primary).lineLimit(1)
            } icon: {
                Image(systemName: "plus.message.fill")
                    .foregroundStyle(Color(uiColor: AccentTheme.current.tint))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("startChat")
    }

    private var joinGroupRow: some View {
        NavigationLink {
            GroupJoinView(model: model) { room in open(room) }
        } label: {
            Label {
                Text("Join a Group by Address")
            } icon: {
                Image(systemName: "person.2")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color(uiColor: AccentTheme.current.tint), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .disabled(!model.session.isReady)
        .accessibilityIdentifier("newGroup")
    }

    private func suggestion(_ chat: ChatSummary) -> some View {
        Button { open(chat.id) } label: {
            HStack(spacing: 12) {
                ChatAvatar(key: chat.id, name: chat.displayTitle, image: model.avatar(for: chat.id), isGroup: model.isGroup(chat.id),
                           isNoteToSelf: chat.isNoteToSelf, size: 40)
                VStack(alignment: .leading) {
                    Text(chat.displayTitle).foregroundStyle(.primary)
                    Text(chat.id).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
