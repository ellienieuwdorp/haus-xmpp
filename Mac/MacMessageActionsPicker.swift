import SwiftUI

// A popover rather than the Character Viewer, which types into whatever text view has focus (the composer) and says
// nothing when closed without a choice; what it types into the search field becomes a result to choose.
struct MacEmojiPicker: View {
    let message: TimelineMessage
    let react: (String) -> Void
    @Environment(\.appearance) private var appearance
    @State private var query = ""
    @State private var quick = TimelineReaction.choices
    @State private var draft: MacQuickReactionsDraft?
    @FocusState private var searchFocused: Bool

    private var recents: [String] { Array(ReactionEmojiMemory.recents().prefix(Self.recentRows * Self.columnCount)) }
    private var selected: Set<String> { draft == nil ? Set(message.reactions.filter(\.isSelected).map(\.emoji)) : [] }
    private var results: [EmojiCatalog.Entry] { EmojiCatalog.search(query) }
    private var canChoose: Bool { draft != nil || message.canReact }
    private var accent: Color { Color(platform: appearance.accent.tint) }
    private static let columnCount = 8
    private static let recentRows = 3
    private static let columns = Array(repeating: GridItem(.fixed(32), spacing: 2), count: columnCount)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            topRow
            searchRow
            grid
            if draft != nil {
                HStack {
                    Button("Reset") { draft?.reset() }
                    Spacer()
                    Button("Done", action: save).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(12)
        .frame(width: 300)
        .background {
            // Escape is a key equivalent here, so it leaves the editor before the popover would close on it.
            if draft != nil {
                Button("Cancel", action: stopEditing)
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
        }
        .onAppear { searchFocused = true }
        .onReceive(NotificationCenter.default.publisher(for: ReactionEmojiMemory.quickReactionsChanged)) { _ in
            quick = TimelineReaction.choices
        }
    }

    @ViewBuilder private var topRow: some View {
        if let draft {
            HStack(spacing: 2) {
                ForEach(Array(draft.slots.enumerated()), id: \.offset) { index, emoji in
                    slot(emoji, at: index, selected: index == draft.selection)
                }
            }
            Text("Click an emoji to replace it.").font(.caption).foregroundStyle(.secondary)
        } else {
            HStack(spacing: 2) {
                ForEach(quick, id: \.self) { button($0, size: 22) }
            }
            if let reason = message.reactionUnavailableReason {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var searchRow: some View {
        HStack(spacing: 4) {
            TextField("Search or enter an emoji", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onSubmit { if let first = results.first { choose(first.emoji) } }
            if draft == nil {
                Button(action: startEditing) {
                    Image(systemName: "gearshape").frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Edit quick reactions")
                .accessibilityLabel("Edit quick reactions")
            }
        }
    }

    private var grid: some View {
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

    private func header(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
    }

    private func button(_ emoji: String, size: CGFloat, name: String? = nil) -> some View {
        let isSelected = selected.contains(emoji)
        let name = name ?? TimelineReaction.name(for: emoji)
        return Button { choose(emoji) } label: {
            Text(emoji).font(.system(size: size))
                .frame(width: 32, height: 32)
                .background(isSelected ? accent.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canChoose)
        .help(name)
        .accessibilityLabel(draft == nil ? MessageActionMenu.reactionTitle(emoji, selected: isSelected) : name)
    }

    private func slot(_ emoji: String, at index: Int, selected: Bool) -> some View {
        let label = "Replace \(TimelineReaction.name(for: emoji))"
        return Button { draft?.select(index) } label: {
            Text(emoji).font(.system(size: 22))
                .frame(width: 32, height: 32)
                .background(selected ? accent.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    if selected { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(accent, lineWidth: 2) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func choose(_ emoji: String) {
        if draft != nil {
            draft?.place(emoji)
            return
        }
        guard message.canReact else { return }
        if !TimelineReaction.choices.contains(emoji) { ReactionEmojiMemory.record(emoji) }
        react(emoji)
    }

    private func startEditing() {
        draft = MacQuickReactionsDraft(quick)
        query = ""
        searchFocused = true
    }

    private func stopEditing() {
        draft = nil
        query = ""
        searchFocused = true
    }

    private func save() {
        if let draft { ReactionEmojiMemory.setQuickReactions(draft.slots) }
        stopEditing()
    }
}
