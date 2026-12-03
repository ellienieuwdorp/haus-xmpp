import MessageStore
import SwiftUI

// One pin: a 62 pt avatar in a 76 pt column with the name under it. Unread is the loud state (accent ring, count badge,
// semibold name); typing is a quiet dots pill; muted is a bell after the name and a grey badge without a ring.
struct PinTile: View {
    let chat: ChatSummary
    let avatar: PlatformImage?
    let isGroup: Bool
    let isTyping: Bool
    let isBlocked: Bool
    let isEditing: Bool
    let isLifted: Bool
    let phase: Int
    let unpin: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isMuted: Bool { chat.notification.isMuted() }
    private var unread: Int { isBlocked ? 0 : chat.unreadCount }

    var body: some View {
        VStack(spacing: 4) {
            ChatAvatar(key: chat.id, name: chat.displayTitle, image: avatar, isGroup: isGroup, isNoteToSelf: chat.isNoteToSelf,
                       size: PinnedDockLayout.avatarSize)
                .padding(4)
                .overlay {
                    if unread > 0, !isMuted { Circle().strokeBorder(Color(platform: AccentTheme.current.tint), lineWidth: 2.5) }
                }
                .overlay(alignment: .topTrailing) {
                    if unread > 0 { DockBadge(count: unread, quiet: isMuted) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if isTyping, !isBlocked { TypingDots().offset(x: 4, y: -2) }
                }
                .overlay(alignment: .topLeading) {
                    if isEditing, !isLifted { UnpinBadge(name: chat.displayTitle, action: unpin).transition(.scale.combined(with: .opacity)) }
                }
            HStack(spacing: 2) {
                Text(chat.displayTitle).lineLimit(1)
                if isMuted { Image(systemName: "bell.slash.fill").imageScale(.small).foregroundStyle(.secondary) }
            }
            .font(.caption.weight(unread > 0 ? .semibold : .regular))
            .foregroundStyle(.primary)
            .padding(.horizontal, 2)
        }
        .frame(width: PinnedDockLayout.columnWidth)
        .contentShape(Rectangle())
        .scaleEffect(isLifted ? 1.1 : 1)
        .shadow(color: .black.opacity(isLifted ? 0.2 : 0), radius: 10, y: 6)
        .modifier(Wobble(isOn: isEditing && !isLifted && !reduceMotion, phase: phase))
    }
}

// The Home Screen's jiggle: about ±1.8°, neighbours out of phase. Reduce Motion keeps the pins still.
struct Wobble: ViewModifier {
    let isOn: Bool
    let phase: Int

    static func angle(at time: TimeInterval, phase: Int) -> Double {
        1.8 * sin(2 * .pi * time / 0.26 + Double(phase) * 2.1)
    }

    func body(content: Content) -> some View {
        TimelineView(.animation(paused: !isOn)) { context in
            content.rotationEffect(.degrees(isOn ? Self.angle(at: context.date.timeIntervalSinceReferenceDate, phase: phase) : 0))
        }
    }
}

// The jiggle state's last tile; it stays still while the pins wobble.
struct AddPinTile: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Circle()
                    .strokeBorder(.secondary, style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                    .frame(width: PinnedDockLayout.avatarSize, height: PinnedDockLayout.avatarSize)
                    .overlay { Image(systemName: "plus").font(.title2.weight(.medium)).foregroundStyle(.secondary) }
                    .padding(4)
                Text("Add").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: PinnedDockLayout.columnWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Pin a Chat")
        .accessibilityIdentifier("pin.add")
    }
}

// A 22 pt red disc in a 44 pt target, over the avatar's top leading edge.
private struct UnpinBadge: View {
    let name: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "minus")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.red, in: Circle())
                .overlay { Circle().strokeBorder(Color(.systemBackground), lineWidth: 1.5) }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .offset(x: -12, y: -12)
        .accessibilityLabel("Unpin \(name)")
    }
}

// The count at the avatar's top trailing edge; grey for a muted chat.
struct DockBadge: View {
    let count: Int
    let quiet: Bool
    @ScaledMetric(relativeTo: .caption) private var height: CGFloat = 22

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.caption.weight(.semibold)).monospacedDigit()
            .foregroundStyle(quiet ? Color.white : Color(platform: AccentTheme.current.bubbleText))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .frame(minWidth: height, minHeight: height, maxHeight: height)
            .background(quiet ? Color(.systemGray) : Color(platform: AccentTheme.current.bubble), in: Capsule())
            .overlay { Capsule().strokeBorder(Color(.systemBackground), lineWidth: 2) }
            .fixedSize()
            .accessibilityHidden(true)
    }
}

private struct TypingDots: View {
    var body: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.secondary)
            .frame(width: 30, height: 18)
            .background(Color(.systemGray5), in: Capsule())
            .overlay { Capsule().strokeBorder(Color(.systemBackground), lineWidth: 2) }
            .accessibilityHidden(true)
    }
}

// "2 ›": unread messages in the pins beyond this edge; a tap scrolls to the nearest of them. A tab flush with the screen
// edge, rounded on its inner side, at the top of a 52 by 44 pt target.
struct EdgeMarkerButton: View {
    let count: Int
    let leading: Bool
    let action: () -> Void

    private var shape: UnevenRoundedRectangle {
        leading ? UnevenRoundedRectangle(bottomTrailingRadius: 12, topTrailingRadius: 12)
            : UnevenRoundedRectangle(topLeadingRadius: 12, bottomLeadingRadius: 12)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 1) {
                if leading { Image(systemName: "chevron.left") }
                Text(count > 99 ? "99+" : "\(count)").monospacedDigit()
                if !leading { Image(systemName: "chevron.right") }
            }
            .font(.footnote.weight(.semibold))
            .imageScale(.small)
            .foregroundStyle(Color(platform: AccentTheme.current.bubbleText))
            .padding(.leading, leading ? 5 : 9)
            .padding(.trailing, leading ? 9 : 5)
            .frame(height: 24)
            .background(Color(platform: AccentTheme.current.bubble), in: shape)
            .overlay { shape.stroke(Color(.systemBackground), lineWidth: 2.5) }
            .frame(minWidth: 52, minHeight: 44, alignment: leading ? .topLeading : .topTrailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(count) unread in pinned chats out of view")
        .accessibilityIdentifier(leading ? "pins.edge.leading" : "pins.edge.trailing")
    }
}
