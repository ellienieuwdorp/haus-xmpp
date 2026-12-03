import MessageStore
import QuickLook
import SwiftUI

// What a viewer needs to open a photo or video from the overview: the item, the media library it pages through (oldest
// first, growing with `loadOlder` and `loadNewer`), and the grid cells' views for its zoom transition.
struct ChatMediaOpenRequest {
    let item: ChatLibraryItem
    let library: ChatMediaLibrary
    let anchors: ChatMediaAnchors
}

// Called as a function, as `openURL` is.
struct ChatMediaOpenAction {
    let handler: @MainActor (ChatMediaOpenRequest) -> Void
    @MainActor func callAsFunction(_ request: ChatMediaOpenRequest) { handler(request) }
}

struct ShowInChatAction {
    let handler: @MainActor (ChatLibraryItem) -> Void
    @MainActor func callAsFunction(_ item: ChatLibraryItem) { handler(item) }
}

extension EnvironmentValues {
    // Opens a downloaded photo or video from the overview's grid; without one the file opens alone in Quick Look.
    @Entry var openChatMedia: ChatMediaOpenAction?
    // Shows an item's message in its chat; without one the menus offer no Show in Chat.
    @Entry var showInChat: ShowInChatAction?
    // False inside an overview tab kept behind the chosen one, whose items count as not on screen.
    @Entry var chatMediaTabShown = true
}

extension View {
    // As `onAppear` for an overview tab's item, which comes on screen only while its tab is chosen: one that appears in
    // a hidden tab runs the action once that tab is chosen.
    func onAppearInShownTab(perform action: @escaping () -> Void) -> some View {
        modifier(ShownTabAppearance(action: action))
    }
}

private struct ShownTabAppearance: ViewModifier {
    let action: () -> Void
    @Environment(\.chatMediaTabShown) private var shown
    @State private var missed = false

    func body(content: Content) -> some View {
        content
            #if os(iOS)
            .onAppear(perform: appeared)
            #else
            // A grouped form builds every row at once, so there a row's appearance says nothing about what is in sight.
            .onScrollVisibilityChange(threshold: 0.01) { if $0 { appeared() } }
            #endif
            .onChange(of: shown) { _, shown in
                guard shown, missed else { return }
                missed = false
                action()
            }
    }

    private func appeared() { if shown { action() } else { missed = true } }
}

// A chat's photos and videos, links and documents, newest first by month. Each tab pages its own library.
struct ChatMediaOverview: View {
    let model: AppModel
    let chatID: String
    @State private var selection: ChatMediaTabSelection

    init(model: AppModel, chatID: String) {
        self.model = model
        self.chatID = chatID
        _selection = State(initialValue: ChatMediaTabSelection(ChatMediaTabMemory.tab(account: model.accountID, chat: chatID)))
    }

    var body: some View {
        #if os(iOS)
        tabs
            .toolbarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .principal) { ChatMediaTabPicker(selection: selection) } }
            .background(Color(uiColor: .systemGroupedBackground))
        #else
        // Above the list, not a bar over it: a bar's material differs from the column's, and the scroll edge effect draws
        // a line under it.
        VStack(spacing: 0) {
            ChatMediaTabPicker(selection: selection).padding(.horizontal, 16).padding(.vertical, 8)
            tabs
        }
        #endif
    }

    private var tabs: some View {
        ChatMediaTabs(model: model, chatID: chatID, selection: selection)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Media, Links and Docs")
    }
}

// An object rather than the overview's own state, so that a choice updates only the views that read it, the picker and
// the tabs, and leaves the toolbar holding the picker as it is.
@MainActor @Observable final class ChatMediaTabSelection {
    var tab: ChatMediaTab

    init(_ tab: ChatMediaTab) { self.tab = tab }
}

#if os(iOS)
// UIKit's own control: in the navigation bar its selection slides more smoothly than a SwiftUI segmented picker's. Only
// the control changes the selection, so nothing is written back to it.
private struct ChatMediaTabPicker: UIViewRepresentable {
    let selection: ChatMediaTabSelection

    private static let width: CGFloat = 300

    func makeUIView(context: Context) -> UISegmentedControl {
        let tabs = ChatMediaTab.allCases
        let control = UISegmentedControl(frame: .zero, actions: tabs.map { tab in
            UIAction(title: tab.title) { [selection] _ in selection.tab = tab }
        })
        control.selectedSegmentIndex = tabs.firstIndex(of: selection.tab) ?? 0
        control.accessibilityLabel = "Category"
        control.accessibilityIdentifier = "chatMedia.tabs"
        return control
    }

    func updateUIView(_ control: UISegmentedControl, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UISegmentedControl, context: Context) -> CGSize? {
        CGSize(width: min(proposal.width ?? Self.width, Self.width), height: uiView.intrinsicContentSize.height)
    }
}
#else
private struct ChatMediaTabPicker: View {
    @Bindable var selection: ChatMediaTabSelection

    var body: some View {
        Picker("Category", selection: $selection.tab) {
            ForEach(ChatMediaTab.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("chatMedia.tabs")
    }
}
#endif

private struct ChatMediaTabs: View {
    let model: AppModel
    let chatID: String
    let selection: ChatMediaTabSelection
    @State private var libraries: [ChatMediaTab: ChatMediaLibrary] = [:]
    @State private var started: Set<ChatMediaTab> = []
    @State private var anchors = ChatMediaAnchors()
    @State private var activation = ChatMediaActivation()
    @Environment(\.openChatMedia) private var openChatMedia
    #if os(iOS)
    @State private var previewSource = PreviewSource()
    #else
    @State private var quickLook: URL?
    #endif

    var body: some View {
        let tab = selection.tab
        let _ = (activation.handler = activate)
        pages(tab)
            #if os(macOS)
            .quickLookPreview($quickLook)
            #endif
            .task(id: "\(tab.rawValue)|\(model.accountID)") { await load(tab) }
            .onChange(of: tab) { _, tab in ChatMediaTabMemory.remember(tab, account: model.accountID, chat: chatID) }
    }

    // A tab once opened stays in the hierarchy, hidden while another is chosen, so a switch builds nothing and each tab
    // keeps its scroll position. On iPhone the navigation bar sets the picker up again, cutting its selection's slide
    // short, whenever the scroll view the bar follows leaves; a kept tab's list never does.
    private func pages(_ tab: ChatMediaTab) -> some View {
        ZStack {
            ForEach(ChatMediaTab.allCases) { page in
                // Another account's library is never shown, even for the moment before the view goes.
                if let library = libraries[page], library.accountID == model.accountID, !model.accountID.isEmpty {
                    let shown = page == tab
                    let state = ChatMediaListState(library: library, started: started.contains(page), tab: page)
                    self.page(state, library: library)
                        .opacity(shown ? 1 : 0)
                        .allowsHitTesting(shown)
                        .accessibilityHidden(!shown)
                        .disabled(!shown)
                        .environment(\.chatMediaTabShown, shown)
                } else if page == tab {
                    ProgressView()
                }
            }
        }
    }

    @ViewBuilder private func page(_ state: ChatMediaListState, library: ChatMediaLibrary) -> some View {
        // An empty list draws its own plain background, so an empty tab is the line alone.
        if library.items.isEmpty {
            if let line = state.emptyLine { ChatMediaEmptyLine(text: line) } else { ProgressView() }
        } else {
            switch state.tab {
            case .media:
                ChatMediaGrid(model: model, chatID: chatID, state: state, anchors: anchors, activate: activation)
            case .links:
                ChatLinkList(model: model, chatID: chatID, state: state)
            case .docs:
                ChatDocumentList(model: model, chatID: chatID, state: state, activate: activation)
            }
        }
    }

    private func load(_ tab: ChatMediaTab) async {
        let account = model.accountID
        guard !account.isEmpty else { return }
        if let held = libraries[tab], held.accountID == account { return }
        let library = model.chatMediaLibrary(chatID: chatID, kind: tab.kind)
        libraries[tab] = library
        started.remove(tab)
        await library.start()
        guard model.accountID == account, libraries[tab] === library else { return }
        started.insert(tab)
    }

    private func activate(_ item: ChatLibraryItem, in library: ChatMediaLibrary) {
        guard item.message.accountID == model.accountID else { return }
        switch ChatMediaAction.decide(localFile: model.localFile(for: item), attachment: item.attachment,
                                      download: model.attachmentDownloads[item.id]) {
        case .open(let file):
            if library.kind == .media, let openChatMedia {
                openChatMedia(ChatMediaOpenRequest(item: item, library: library, anchors: anchors))
            } else {
                preview(file, title: item.attachment?.name)
            }
        case .download: model.downloadAttachment(of: item)
        case .wait, .unavailable: break
        }
    }

    private func preview(_ file: URL, title: String?) {
        #if os(iOS)
        ChatMediaPresentation.preview(file, title: title, source: previewSource)
        #else
        quickLook = file
        #endif
    }
}

// What a tap on an item does, held by reference: a closure passed to the tabs would differ on every update and make
// SwiftUI rebuild each kept tab, hidden ones included, whenever the picker moves.
@MainActor final class ChatMediaActivation {
    var handler: (ChatLibraryItem, ChatMediaLibrary) -> Void = { _, _ in }

    func callAsFunction(_ item: ChatLibraryItem, in library: ChatMediaLibrary) { handler(item, library) }
}

// One tab's library and whether its first page has been answered, so an empty tab says so only once it is known.
@MainActor struct ChatMediaListState {
    let library: ChatMediaLibrary
    let started: Bool
    let tab: ChatMediaTab

    var emptyLine: String? {
        guard started, library.items.isEmpty, !library.isLoading else { return nil }
        return library.failed ? tab.failedLine : tab.emptyLine
    }

    var showsProgress: Bool { library.isLoading || (library.hasOlder && !library.items.isEmpty) }

    // Asked for by the progress row as it comes on screen, and again whenever a page lands while it is still there.
    func loadOlder() async {
        guard !library.items.isEmpty, library.hasOlder else { return }
        await library.loadOlder()
    }
}

struct ChatMediaGrid: View {
    let model: AppModel
    let chatID: String
    let state: ChatMediaListState
    let anchors: ChatMediaAnchors
    let activate: ChatMediaActivation
    @State private var width: CGFloat = 0
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    #if os(macOS)
    @FocusState private var focused: String?
    #endif

    private static let spacing: CGFloat = 2
    #if os(iOS)
    private static let minimumSide: CGFloat = 110, headerInset: CGFloat = 16
    #else
    // The inspector's column runs a few points past its rounded glass card on each side, and a scroll view's content
    // fills the column; the margin keeps the grid inside the card.
    private static let minimumSide: CGFloat = 96, headerInset: CGFloat = 2, margin: CGFloat = 10
    #endif

    // Three across a phone in portrait and the Mac's inspector; more as the width allows.
    private var columns: Int { max(3, Int((width + Self.spacing) / (Self.minimumSide + Self.spacing))) }

    var body: some View {
        let months = ChatMediaFormat.months(state.library.items, date: \.sentAt, calendar: calendar, locale: locale)
        let columns = columns
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing), count: columns), spacing: Self.spacing) {
                        ForEach(months) { month in
                            Section {
                                ForEach(month.items) { item in cell(item) }
                            } header: {
                                ChatMediaMonthHeader(title: month.title).padding(.horizontal, Self.headerInset)
                            }
                        }
                    }
                    if state.showsProgress { ChatMediaProgressRow(state: state) }
                }
            }
            #if os(macOS)
            .contentMargins(.horizontal, Self.margin, for: .scrollContent)
            .onMoveCommand { direction in
                let ids = months.flatMap { $0.items.map(\.id) }
                let move: ChatMediaGridFocus.Move = switch direction {
                case .left: .left
                case .right: .right
                case .up: .up
                default: .down
                }
                guard let next = ChatMediaGridFocus.step(from: focused.flatMap(ids.firstIndex(of:)), move, columns: columns,
                                                         sections: months.map(\.items.count)) else { return }
                focused = ids[next]
                proxy.scrollTo(ids[next])
            }
            #endif
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .accessibilityIdentifier("chatMedia.grid")
    }

    private func cell(_ item: ChatLibraryItem) -> some View {
        let file = model.localFile(for: item)
        let action = ChatMediaAction.decide(localFile: file, attachment: item.attachment, download: model.attachmentDownloads[item.id])
        let sender = ChatMediaFormat.sender(item.senderID, isOutgoing: item.isOutgoing, isGroup: model.isGroup(chatID),
                                           chatTitle: model.chatName(for: chatID))
        return ChatMediaCell(item: item, file: file, action: action, sender: sender, anchors: anchors) { activate(item, in: state.library) }
            .id(item.id)
            #if os(macOS)
            .focused($focused, equals: item.id)
            #endif
            .onAppearInShownTab { model.libraryItemsShown([item], in: chatID) }
    }
}

struct ChatLinkList: View {
    let model: AppModel
    let chatID: String
    let state: ChatMediaListState
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale

    var body: some View {
        let months = ChatMediaFormat.months(state.library.items, date: \.sentAt, calendar: calendar, locale: locale)
        GroupedList {
            ForEach(months) { month in
                Section {
                    ForEach(month.items) { item in
                        ForEach(item.links, id: \.self) { url in
                            ChatLinkRow(model: model, item: item, url: url)
                                .onAppearInShownTab { model.linkDisplayed(url, in: item.message) }
                        }
                    }
                } header: {
                    ChatMediaMonthHeader(title: month.title)
                }
            }
            if state.showsProgress { ChatMediaProgressRow(state: state).listRowBackground(Color.clear) }
        }
        .groupedListStyle()
        .accessibilityIdentifier("chatMedia.links")
    }
}

struct ChatDocumentList: View {
    let model: AppModel
    let chatID: String
    let state: ChatMediaListState
    let activate: ChatMediaActivation
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale

    var body: some View {
        let months = ChatMediaFormat.months(state.library.items, date: \.sentAt, calendar: calendar, locale: locale)
        let isGroup = model.isGroup(chatID), title = model.chatName(for: chatID)
        GroupedList {
            ForEach(months) { month in
                Section {
                    ForEach(month.items) { item in
                        let file = model.localFile(for: item)
                        ChatDocumentRow(item: item, file: file,
                                        action: ChatMediaAction.decide(localFile: file, attachment: item.attachment,
                                                                       download: model.attachmentDownloads[item.id]),
                                        sender: ChatMediaFormat.sender(item.senderID, isOutgoing: item.isOutgoing, isGroup: isGroup, chatTitle: title)) {
                            activate(item, in: state.library)
                        }
                        .onAppearInShownTab { model.libraryItemsShown([item], in: chatID) }
                    }
                } header: {
                    ChatMediaMonthHeader(title: month.title)
                }
            }
            if state.showsProgress { ChatMediaProgressRow(state: state).listRowBackground(Color.clear) }
        }
        .groupedListStyle()
        .accessibilityIdentifier("chatMedia.docs")
    }
}
