import MessageStore
import SwiftUI
import UIKit

// The message menu's static pieces. MessageActionsOverlay moves them; nothing here animates on its own except the blur,
// which goes through MenuMotion like the rest.

// A glass capsule of reaction buttons: the quick reactions and More above the bubble.
final class ReactionStrip: UIVisualEffectView {
    private(set) var buttons: [UIButton] = []

    init(_ emojis: [String], selected: Set<String>, enabled: Bool, height: CGFloat, react: @escaping (String) -> Void,
         more: (() -> Void)? = nil) {
        super.init(effect: UIGlassEffect(style: .regular))
        cornerConfiguration = .capsule()
        buttons = emojis.map { Self.reactionButton($0, selected: selected.contains($0), react: react) }
        if let more { buttons.append(Self.moreButton(more)) }
        bounds.size = CGSize(width: 10 + CGFloat(buttons.count) * 46, height: height)
        // Clips the buttons sliding in from below the capsule's edge.
        let clip = UIView(frame: bounds)
        clip.layer.cornerRadius = height / 2
        clip.clipsToBounds = true
        contentView.addSubview(clip)
        for (index, button) in buttons.enumerated() {
            button.frame = CGRect(x: 6 + CGFloat(index) * 46, y: (height - 44) / 2, width: 44, height: 44)
            button.isEnabled = enabled
            clip.addSubview(button)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private static func reactionButton(_ emoji: String, selected: Bool, react: @escaping (String) -> Void) -> UIButton {
        var config = UIButton.Configuration.plain()
        var title = AttributedString(emoji)
        title.font = .systemFont(ofSize: 26)
        config.attributedTitle = title
        config.contentInsets = .zero
        config.background.cornerRadius = 22
        config.background.backgroundColor = selected ? AccentTheme.current.tint.withAlphaComponent(0.2) : .clear
        let button = UIButton(configuration: config, primaryAction: UIAction { _ in react(emoji) })
        button.accessibilityIdentifier = emoji
        button.accessibilityLabel = MessageActionMenu.reactionTitle(emoji, selected: selected)
        return button
    }

    private static func moreButton(_ more: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        config.baseForegroundColor = .secondaryLabel
        config.contentInsets = .zero
        config.background.backgroundColor = UIColor.label.withAlphaComponent(0.08)
        config.background.cornerRadius = 18
        config.background.backgroundInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
        let button = UIButton(configuration: config, primaryAction: UIAction { _ in more() })
        button.accessibilityLabel = "More reactions"
        button.accessibilityIdentifier = "moreReactions"
        return button
    }
}

// Widens, then wraps, for titles that don't fit, and scrolls when the overlay gives it less than `contentHeight`. The
// hairlines sit on the row edges and add no height.
final class MessageActionMenuView: UIVisualEffectView {
    let scroller = MenuScroller()
    let contentHeight: CGFloat

    init(_ actions: [MessageAction], widest: CGFloat, traits: UITraitCollection, choose: @escaping (MessageAction) -> Void) {
        let rows = actions.map { MessageActionRow($0, traits: traits) }
        let width = min(widest, rows.map(\.widthOnOneLine).reduce(250, max))
        var y: CGFloat = 0
        for row in rows {
            row.frame = CGRect(x: 0, y: y, width: width, height: row.height(width: width))
            y = row.frame.maxY
        }
        contentHeight = y
        super.init(effect: UIGlassEffect(style: .regular))
        cornerConfiguration = .corners(radius: .fixed(14))
        bounds.size = CGSize(width: width, height: y)
        scroller.frame = bounds
        scroller.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroller.contentSize = bounds.size
        contentView.addSubview(scroller)
        let hairline = 1 / max(1, traits.displayScale)
        for (action, row) in zip(actions, rows) {
            row.addAction(UIAction { _ in choose(action) }, for: .touchUpInside)
            scroller.addSubview(row)
            guard row.frame.minY > 0 else { continue }
            let separator = UIView(frame: CGRect(x: 16, y: row.frame.minY, width: width - 16, height: hairline))
            separator.backgroundColor = .separator
            scroller.addSubview(separator)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

// Holds still, and clips nothing, while all of its content fits.
final class MenuScroller: UIScrollView {
    init() {
        super.init(frame: .zero)
        contentInsetAdjustmentBehavior = .never
        cornerConfiguration = .corners(radius: .fixed(14))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scrolls = contentSize.height > bounds.height
        guard scrolls != isScrollEnabled || scrolls != clipsToBounds else { return }
        isScrollEnabled = scrolls
        clipsToBounds = scrolls
        delaysContentTouches = scrolls
    }

    // By default a drag that starts on a control never scrolls.
    override func touchesShouldCancel(in view: UIView) -> Bool { true }
}

private final class MessageActionRow: UIControl {
    private static let inset: CGFloat = 16
    private static let spacing: CGFloat = 12
    private let title = UILabel()
    private let icon = UIImageView()

    init(_ action: MessageAction, traits: UITraitCollection) {
        super.init(frame: .zero)
        let colour: UIColor = action.kind == .unsend ? .systemRed : .label
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
        title.text = action.title
        title.font = font
        title.numberOfLines = 0
        title.textColor = colour
        icon.image = UIImage(systemName: action.symbol, withConfiguration: UIImage.SymbolConfiguration(font: font))
        icon.tintColor = colour
        icon.contentMode = .center
        for view in [title, icon] as [UIView] {
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        isAccessibilityElement = true
        accessibilityLabel = action.title
        accessibilityTraits = .button
    }

    private var besideTitle: CGFloat { icon.intrinsicContentSize.width + Self.spacing + 2 * Self.inset }
    var widthOnOneLine: CGFloat { ceil(title.intrinsicContentSize.width + besideTitle) }

    func height(width: CGFloat) -> CGFloat {
        max(44, ceil(title.sizeThatFits(CGSize(width: width - besideTitle, height: .greatestFiniteMagnitude)).height) + 22)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isHighlighted: Bool {
        didSet { [title, icon].forEach { $0.alpha = isHighlighted ? 0.5 : 1 } }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = icon.intrinsicContentSize
        icon.frame = CGRect(x: bounds.width - Self.inset - size.width, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
        title.frame = CGRect(x: Self.inset, y: 0, width: max(0, bounds.width - besideTitle), height: bounds.height)
    }
}

// Animates the effect, never its alpha (UIKit forbids that for effect views). The scrim is a sibling view: a background
// colour on the effect view's content view is not animated when the effect changes in the same block.
final class BlurScrimView: UIView {
    private static let scrimColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.2) : UIColor(white: 0, alpha: 0.2) }
    private let blur = UIVisualEffectView(effect: nil)
    private let scrim = UIView()
    private var active = false

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        for view in [blur, scrim] as [UIView] {
            view.frame = bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        scrim.backgroundColor = Self.scrimColor
        scrim.alpha = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setActive(_ active: Bool) {
        guard active != self.active else { return }
        self.active = active
        MenuMotion.curve(active ? 0.2 : 0.3, .curveEaseOut) { [self] in
            blur.effect = active ? UIBlurEffect(style: .regular) : nil
            scrim.alpha = active ? 1 : 0
        }
    }
}

// A bubble and the reactions hanging off it, as the press squeezes them and the menu lifts them. Frames are window
// coordinates and ignore the squeeze.
@MainActor
struct BubbleLift {
    let bubble: UIView
    let reactions: UIView

    // The part of the bubble the menu lifts, in the bubble's coordinates. Of a bubble taller than the window that is what
    // is on screen: UIKit's snapshot of all of it can come out blank, and no menu would fit beside it.
    var part: CGRect {
        let frame = Self.restingFrame(of: bubble)
        guard let window = bubble.window, frame.height > window.bounds.height else { return bubble.bounds }
        let top = max(frame.minY, 0), bottom = min(frame.maxY, window.bounds.height)
        return CGRect(x: 0, y: top - frame.minY, width: frame.width, height: max(0, bottom - top))
    }

    func frame(of part: CGRect) -> CGRect {
        let frame = Self.restingFrame(of: bubble)
        return part.offsetBy(dx: frame.minX, dy: frame.minY)
    }

    static func restingFrame(of view: UIView) -> CGRect {
        guard let centre = view.superview?.convert(view.center, to: nil) else { return .zero }
        return CGRect(x: centre.x - view.bounds.width / 2, y: centre.y - view.bounds.height / 2, width: view.bounds.width, height: view.bounds.height)
    }

    // Around the middle of the lifted part, so a long text does not slide under the finger.
    func squeeze(_ scale: CGFloat) {
        let part = part
        let pivot = CGPoint(x: part.midX - bubble.bounds.midX, y: part.midY - bubble.bounds.midY)
        bubble.transform = .scale(scale, about: pivot)
        let fromReactions = CGPoint(x: bubble.center.x + pivot.x - reactions.center.x, y: bubble.center.y + pivot.y - reactions.center.y)
        reactions.transform = .scale(scale, about: fromReactions)
    }

    func picture(of part: CGRect, shape: CGPath) -> UIView? {
        let picture = bubble.resizableSnapshotView(from: part, afterScreenUpdates: false, withCapInsets: .zero)
        if part != bubble.bounds {
            let rounded = CAShapeLayer()
            rounded.path = shape
            picture?.layer.mask = rounded
        }
        return picture
    }

    // They hang off the bubble's end, which a part may leave out.
    func reactionsPicture(with part: CGRect) -> UIView? {
        part.maxY < bubble.bounds.maxY - 0.5 ? nil : reactions.snapshotView(afterScreenUpdates: false)
    }
}

// Touches between the subviews fall through to whatever lies behind.
final class PassThroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

extension CGAffineTransform {
    // Scales around `point`, given from the view's centre.
    static func scale(_ scale: CGFloat, about point: CGPoint) -> CGAffineTransform {
        CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: point.x * (1 - scale), ty: point.y * (1 - scale))
    }
}

// The confirmations about one message.
struct MessageDialogs: View {
    let model: AppModel
    let title: String
    let isGroup: Bool
    let messageID: String?
    @Binding var retryMessageID: String?
    @Binding var unsendMessageID: String?
    @Binding var blockRequest: BlockRequest?
    let onUnsend: (String) -> Void

    private var rejection: String? { retryMessageID.flatMap { id in model.messages.first { $0.id == id }?.rejection } }
    // A file failed when encryption was set up again has lost its key, so the store refuses a retry.
    private var retryIsImpossible: Bool { rejection == MessageStore.encryptionResetRejection }

    var body: some View {
        Color.clear
            .confirmationDialog(retryIsImpossible ? "This file can’t be sent" : "Send this message again?", item: $retryMessageID,
                                titleVisibility: .visible) { id in
                if retryIsImpossible {
                    Button("OK", role: .cancel) {}
                } else {
                    Button("Send again") { Task { await model.retryMessage(id) } }
                    Button("Cancel", role: .cancel) {}
                }
            } message: { _ in
                if retryIsImpossible {
                    Text(RejectionCopy.reason(MessageStore.encryptionResetRejection, isGroup: isGroup))
                } else if let rejection {
                    Text("It wasn't delivered. \(RejectionCopy.reason(rejection, isGroup: isGroup)) Sending again only helps once that has changed.")
                } else {
                    Text("The recipient may already have it. Sending again could create a duplicate.")
                }
            }
            .confirmationDialog("Unsend this message?", item: $unsendMessageID, titleVisibility: .visible) { id in
                Button("Unsend", role: .destructive) {
                    Task { await model.unsend(messageID: id) }
                    onUnsend(id)
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("It disappears here. \(isGroup ? "Members" : title) may still see it if their app doesn't support unsending.")
            }
            .blockConfirmation(model: model, request: $blockRequest)
    }
}

// A confirmation dialog is a popover pointing at the view it is attached to, so this clear one stays over the visible
// part of the message's bubble.
final class MessageDialogAnchor: UIHostingController<MessageDialogs?> {
    private var messageID: String?

    func place(_ dialogs: MessageDialogs?, in timeline: UIViewController, viewport: TimelineViewport, bubble: (String) -> UIView?) {
        if let dialogs { messageID = dialogs.messageID }
        if let messageID { follow(bubble(messageID), in: timeline, viewport: viewport) }
        // Last: a dialog reads its anchor's position as it appears.
        guard let dialogs else { return }
        if parent == nil { install(in: timeline) }
        rootView = dialogs
    }

    // Without a bubble on screen the dialog points at the composer, never at another message.
    private func follow(_ bubble: UIView?, in timeline: UIViewController, viewport: TimelineViewport) {
        let container: UIView = timeline.view
        let composerEdge = CGRect(x: 0, y: container.bounds.maxY, width: container.bounds.width, height: 0)
        let frame = viewport.visiblePart(of: bubble.map { $0.convert($0.bounds, to: container) } ?? composerEdge)
        guard frame != view.frame else { return }
        view.frame = frame
        // A popover already up reads its source again only as its container lays out.
        timeline.presentedViewController?.popoverPresentationController?.containerView?.setNeedsLayout()
    }

    private func install(in timeline: UIViewController) {
        safeAreaRegions = []
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        timeline.addChild(self)
        timeline.view.addSubview(view)
        didMove(toParent: timeline)
    }
}
