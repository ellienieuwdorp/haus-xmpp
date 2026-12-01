import SwiftUI

// A popover rather than the Character Viewer, which types into whatever text view has focus (the composer) and says
// nothing when closed without a choice; what it types into the search field becomes a result to choose.
struct MacEmojiPicker: View {
    let message: TimelineMessage
    let react: (String) -> Void
    @Environment(\.appearance) private var appearance
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var recents: [String] { Array(ReactionEmojiMemory.recents().prefix(Self.recentRows * Self.columnCount)) }
    private var selected: Set<String> { Set(message.reactions.filter(\.isSelected).map(\.emoji)) }
    private var results: [EmojiCatalog.Entry] { EmojiCatalog.search(query) }
    private static let columnCount = 8
    private static let recentRows = 3
    private static let columns = Array(repeating: GridItem(.fixed(32), spacing: 2), count: columnCount)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 2) {
                ForEach(TimelineReaction.choices, id: \.self) { button($0, size: 22) }
            }
            if let reason = message.reactionUnavailableReason {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
            TextField("Search or enter an emoji", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onSubmit { if let first = results.first { choose(first.emoji) } }
            ScrollView {
                LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 2) {
                    if query.isEmpty {
                        if !recents.isEmpty {
                            Section {
                                ForEach(recents, id: \.self) { button($0, size: 20) }
                            } header: { header("Recent") }
                        }
                        ForEach(EmojiCatalog.Category.allCases, id: \.self) { category in
                            Section {
                                ForEach(EmojiCatalog.entries(in: category), id: \.emoji) { entry in button(entry.emoji, size: 20, name: entry.name) }
                            } header: { header(category.title) }
                        }
                    } else {
                        ForEach(results, id: \.emoji) { entry in button(entry.emoji, size: 20, name: entry.name) }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(height: 220)
            .overlay {
                if results.isEmpty { Text("No emoji found").font(.callout).foregroundStyle(.secondary) }
            }
        }
        .padding(12)
        .frame(width: 300)
        .disabled(!message.canReact)
        .onAppear { searchFocused = true }
    }

    private func header(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
    }

    private func button(_ emoji: String, size: CGFloat, name: String? = nil) -> some View {
        let isSelected = selected.contains(emoji)
        return Button { choose(emoji) } label: {
            Text(emoji).font(.system(size: size))
                .frame(width: 32, height: 32)
                .background(isSelected ? Color(platform: appearance.accent.tint).opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(name ?? TimelineReaction.name(for: emoji))
        .accessibilityLabel(MessageActionMenu.reactionTitle(emoji, selected: isSelected))
    }

    private func choose(_ emoji: String) {
        guard message.canReact else { return }
        if !TimelineReaction.choices.contains(emoji) { ReactionEmojiMemory.record(emoji) }
        react(emoji)
    }
}
