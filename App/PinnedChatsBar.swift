import MessageStore
import SwiftUI

// The pins folded into the bottom bar while the list scrolls down: the first three faces in pin order and one unread
// total. It is one target; its tap stands the pins back up and never opens a chat.
struct PinnedCapsule: View {
    @Bindable var model: AppModel
    let pins: [ChatSummary]
    let action: () -> Void

    private var unread: Int {
        PinnedDockLayout.unreadTotal(pins.map {
            PinnedDockLayout.loudUnread($0.unreadCount, isMuted: $0.notification.isMuted(), isBlocked: model.isBlocked($0.id))
        })
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: -10) {
                ForEach(PinnedDockLayout.capsuleFaces(pins)) { chat in
                    ChatAvatar(key: chat.id, name: chat.displayTitle, image: model.avatar(for: chat.id), isGroup: model.isGroup(chat.id),
                               isNoteToSelf: chat.isNoteToSelf, size: 30)
                        .overlay { Circle().strokeBorder(Color(.systemBackground), lineWidth: 1.5) }
                }
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 44)
            .overlay(alignment: .topTrailing) {
                if unread > 0 { DockBadge(count: unread, quiet: false).offset(x: 12, y: -6) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Pinned chats")
        .accessibilityValue(unread > 0 ? "\(unread) unread" : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
        .accessibilityShowsLargeContentViewer { Label("Pinned chats", systemImage: "pin.fill") }
        .accessibilityIdentifier("pinnedCapsule")
    }
}

// Solid behind the dock and down to the screen's bottom, with the list fading out over 54 pt above it, so no row text
// shows behind a pin. Reduce Transparency turns the fade into a hard edge with a hairline.
struct DockBand: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    static let fade: CGFloat = 54

    var body: some View {
        VStack(spacing: 0) {
            if reduceTransparency {
                Divider()
            } else {
                LinearGradient(colors: [Color(.systemBackground).opacity(0), Color(.systemBackground)], startPoint: .top, endPoint: .bottom)
                    .frame(height: Self.fade)
            }
            Color(.systemBackground)
        }
        .padding(.top, reduceTransparency ? 0 : -Self.fade)
        .ignoresSafeArea(edges: .bottom)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// The one-time card at zero pins, above the search bar, for a chat opened on three different days of a week.
struct PinSuggestionCard: View {
    let chat: ChatSummary
    let avatar: PlatformImage?
    let isGroup: Bool
    let notNow: () -> Void
    let pin: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                ChatAvatar(key: chat.id, name: chat.displayTitle, image: avatar, isGroup: isGroup, isNoteToSelf: chat.isNoteToSelf, size: 44)
                Text("Pin \(chat.displayTitle) for one-tap access?")
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Button(action: notNow) {
                    Text("Not Now").frame(maxWidth: .infinity, minHeight: 44).background(Color(.systemBackground), in: Capsule())
                }
                .accessibilityIdentifier("pinSuggestion.notNow")
                Button(action: pin) {
                    Text("Pin").foregroundStyle(Color(platform: AccentTheme.current.bubbleText))
                        .frame(maxWidth: .infinity, minHeight: 44).background(Color(platform: AccentTheme.current.bubble), in: Capsule())
                }
                .accessibilityIdentifier("pinSuggestion.pin")
            }
            .font(.body.weight(.semibold))
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 24))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pinSuggestion")
    }
}

// The one-time pill above the dock at the second pin: dark in light mode, light in dark mode. Any touch dismisses it.
struct PinHoldTip: View {
    let dismiss: () -> Void

    var body: some View {
        Button(action: dismiss) {
            Label("Hold a pin to move or remove it", systemImage: "arrow.left.and.right")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color(.systemBackground))
                .padding(.horizontal, 16)
                .frame(minHeight: 40)
                .background(Color(.label), in: Capsule())
                .padding(.horizontal, 16)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Dismisses this tip")
        .accessibilityIdentifier("pinHoldTip")
    }
}

// At accessibility text sizes and beside a vertical bar the pins are list rows under this header.
struct PinnedSectionHeader: View {
    let edit: () -> Void

    var body: some View {
        HStack {
            Text("Pinned")
            Spacer(minLength: 8)
            Button("Edit", action: edit)
                .foregroundStyle(Color(platform: AccentTheme.current.tint))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityLabel("Edit pinned chats")
                .accessibilityIdentifier("pinnedSection.edit")
        }
    }
}

// iPhone Duo's outer display and open landscape move the bars to a side edge, where a bottom dock has no anchor.
@available(iOS 27.1, *)
struct VerticalBarReader: View {
    @Binding var isVertical: Bool

    // `toolbarVerticalEdge` is missing from SDKs before 27.1; the gate is the SwiftUICore of the 27.2 SDK, which carries
    // it. Built with an older SDK the reader never reports a side bar.
    #if canImport(SwiftUICore, _version: 8.1.13)
    @Environment(\.toolbarVerticalEdge) private var edge

    var body: some View {
        Color.clear.onChange(of: edge, initial: true) { isVertical = edge != nil }
    }
    #else
    var body: some View { Color.clear }
    #endif
}
