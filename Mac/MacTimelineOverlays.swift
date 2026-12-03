import SwiftUI

// Over an opaque backing, so rows passing under it never show through; its own view, so its movement redraws nothing.
struct MacDayChip: View {
    let controller: MacTimelineController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let chip = controller.dayChip {
                Text(chip.text)
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .frame(height: MacTimelineController.chipHeight)
                    .background(.quaternary, in: Capsule())
                    .background(Color(nsColor: .textBackgroundColor), in: Capsule())
                    .opacity(chip.opacity)
                    // Reduce Motion: it fades where it rests instead of being pushed up.
                    .offset(y: reduceMotion ? MacTimelineController.chipLine : chip.top)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
        }
        // Only its coming and going; it follows the rows unanimated.
        .animation(.easeOut(duration: controller.dayChipFade), value: controller.dayChip != nil)
    }
}

struct MacJumpToNewest: View {
    let controller: MacTimelineController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let diameter: CGFloat = 36

    var body: some View {
        let unread = controller.unreadCount, shown = controller.showsJumpToNewest
        ZStack {
            if shown {
                Button { controller.jump() } label: {
                    Image(systemName: "chevron.down").font(.system(size: 15, weight: .semibold))
                }
                .buttonStyle(CircularGlassButtonStyle(diameter: Self.diameter, tinted: false))
                .overlay { if unread > 0 { MacUnreadBadge(count: unread).offset(y: -Self.diameter / 2 - 2) } }
                .accessibilityLabel("Scroll to Newest Message")
                .accessibilityValue(unread == 0 ? "" : unread == 1 ? "1 unread message" : "\(unread) unread messages")
                .accessibilityIdentifier("jumpToNewest")
                .help("Scroll to the newest message")
                .padding(.trailing, MacTimelineController.jumpTrailing).padding(.bottom, MacTimelineController.jumpBottom)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .animation(.easeOut(duration: 0.2), value: shown)
    }
}

private struct MacUnreadBadge: View {
    let count: Int
    @Environment(\.appearance) private var appearance

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.footnote.weight(.semibold)).monospacedDigit()
            .foregroundStyle(Color(nsColor: appearance.accent.bubbleText))
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18, maxHeight: 18)
            .background(Color(nsColor: appearance.accent.bubble), in: Capsule())
            .fixedSize()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
