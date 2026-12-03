import MessageStore
import SwiftUI

// "Pin a Chat": the unpinned chats, newest first. A tap pins the chat after the others and closes the sheet.
struct PinChatPicker: View {
    @Bindable var model: AppModel
    @State private var query = ""
    @State private var showingLimit = false
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel) { self.model = model }

    var body: some View {
        let candidates = PinnedChatsPage.candidates(model.chats, query: query, accountID: model.accountID)
        NavigationStack {
            List {
                Section {
                    ForEach(candidates) { chat in
                        Button { pin(chat.id) } label: { PinnedChatLabel(model: model, chat: chat) }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.isButton)
                            .accessibilityIdentifier("pinCandidate")
                    }
                } header: {
                    if query.isEmpty, !candidates.isEmpty { Text("Recent") }
                }
            }
            .overlay {
                if candidates.isEmpty {
                    if query.isEmpty {
                        ContentUnavailableView("No Chats to Pin", systemImage: "pin")
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            .searchable(text: $query, placement: .underTitle, prompt: "Search")
            .navigationTitle("Pin a Chat")
            .navigationSubtitle(PinnedChatsPage.countLabel(model.pinnedChats.count))
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                        .accessibilityIdentifier("closePinPicker")
                }
            }
            .pinLimitAlert(isPresented: $showingLimit, model: model) { dismiss() }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        // Solid at every detent, so the dock never shows through a half-height sheet.
        .presentationBackground(Color.groupedBackground)
    }

    private func pin(_ chatID: String) {
        let account = model.accountID
        Task {
            let outcome = await model.pin(chatID)
            guard model.accountID == account else { return }
            if outcome == .limitReached { showingLimit = true } else { dismiss() }
        }
    }
}
