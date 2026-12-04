import SwiftUI

// The same steps on the iPhone's sheet and in the Mac's popover: the chats, then what is sent, then how it went. iOS gives
// a share extension a full-height sheet only, so every step fills it.
struct ShareRootView: View {
    @Bindable var model: ShareModel
    let close: () -> Void
    var hold: (Bool) -> Void = { _ in }
    @State private var path: [ShareRoute] = []
    #if os(iOS)
    @State private var media = ShareMedia()
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    enum ShareRoute: Hashable { case approval }

    var body: some View {
        content
            .overlay { if showsCard { card.transition(.opacity) } }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: showsCard)
            .shorteningDialog(model.offer) { model.answer($0, accepted: $1) }
            #if os(iOS)
            .task(id: model.hasItems) { if model.hasItems, model.hasMedia { await media.prepare(for: model) } }
            #endif
            .onChange(of: holdsSheet, initial: true) { _, holds in hold(holds) }
            .onChange(of: model.isSent) { _, sent in
                guard sent else { return }
                AccessibilityNotification.Announcement("Sent").post()
                close()
            }
    }

    private var holdsSheet: Bool {
        switch model.phase {
        case .sending: true
        case .finished, .unavailable: false
        default: model.opensSuggestion || !path.isEmpty
        }
    }

    private var showsCard: Bool { model.phase == .sending || model.phase == .finished }

    private var card: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.4).ignoresSafeArea().accessibilityHidden(true)
            ShareProgressCard(model: model, close: close)
        }
        .accessibilityAddTraits(.isModal)
    }

    @ViewBuilder private var content: some View {
        if case .unavailable(let message) = model.phase {
            ContentUnavailableView {
                Label("Can't share", systemImage: "square.and.arrow.up.trianglebadge.exclamationmark")
            } description: {
                Text(message)
            } actions: {
                Button("Close", action: close).keyboardShortcut(.cancelAction)
            }
        } else if model.opensSuggestion {
            if model.phase != .loading, model.hasItems { NavigationStack { approval(cancel: close, returns: false) } }
            else { ShareWaitingView(dark: model.hasMedia, cancel: close) }
        } else {
            NavigationStack(path: $path) {
                SharePickerView(model: model, next: { path = [.approval] }, cancel: close)
                    .navigationDestination(for: ShareRoute.self) { _ in approval(cancel: { path = [] }, returns: true) }
            }
        }
    }

    @ViewBuilder private func approval(cancel: @escaping () -> Void, returns: Bool) -> some View {
        #if os(iOS)
        if model.hasMedia { ShareMediaView(model: model, media: media, returns: returns, cancel: cancel) }
        else { ShareApprovalView(model: model, cancel: returns ? nil : cancel) }
        #else
        ShareApprovalView(model: model, cancel: returns ? nil : cancel)
        #endif
    }
}

// A suggested chat opens on its approval; a short wait shows nothing that would flash by.
private struct ShareWaitingView: View {
    let dark: Bool
    let cancel: () -> Void
    @State private var slow = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            (dark ? Color.black : Color.clear).ignoresSafeArea()
            if slow {
                VStack(spacing: 20) {
                    ProgressView().controlSize(.large).accessibilityLabel("Preparing")
                    Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                }
            }
        }
        .environment(\.colorScheme, dark ? .dark : scheme)
        .task {
            guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
            slow = true
        }
    }
}

enum ShareCopy {
    static func names(_ chats: [ShareRules.Chat]) -> String {
        ListFormatter.localizedString(byJoining: chats.map(\.displayTitle))
    }

    static func rowLabel(_ chat: ShareRules.Chat, trust: ConversationTrust, reason: String?) -> String {
        let kind = chat.isGroup ? "group" : nil
        let state = reason ?? (trust.level == .pending ? nil : trust.pill.lowercased())
        return [chat.displayTitle, kind, state].compactMap { $0 }.joined(separator: ", ")
    }

    static func delivery(_ delivery: ShareModel.Delivery) -> String {
        switch delivery {
        case .sending: "Sending…"
        case .sent: "Sent"
        case .queued: "Queued"
        case .failed: "Not sent"
        case .incomplete: "Not all saved"
        }
    }

    static func leftOut(skipped: Int, unreadable: Int) -> String? {
        var parts: [String] = []
        if skipped > 0 { parts.append("Only the first \(SharedItemIntake.maximumFiles) files are shared.") }
        if unreadable > 0 { parts.append(unreadable == 1 ? "One item couldn't be read." : "\(unreadable) items couldn't be read.") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}
