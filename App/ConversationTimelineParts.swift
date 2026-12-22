import QuickLook
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import XMPPProtocol

@MainActor
final class PreviewSource: NSObject, QLPreviewControllerDataSource, @preconcurrency QLPreviewControllerDelegate {
    // Immutable so Quick Look may read it from any thread.
    final class Item: NSObject, QLPreviewItem, Sendable {
        let previewItemURL: URL?
        let previewItemTitle: String?
        init(url: URL, title: String?) { previewItemURL = url; previewItemTitle = title }
    }
    var item: Item?
    // A delivered file is not a draft: no Markup.
    func previewController(_ controller: QLPreviewController, editingModeFor previewItem: any QLPreviewItem) -> QLPreviewItemEditingMode { .disabled }
    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { item == nil ? 0 : 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
        item ?? Item(url: URL(fileURLWithPath: "/"), title: nil)
    }

    func present(_ url: URL, title: String?, from presenter: UIViewController) {
        guard presenter.presentedViewController == nil else { return }
        item = Item(url: url, title: title)
        let viewer = QLPreviewController()
        viewer.dataSource = self
        viewer.delegate = self
        presenter.present(viewer, animated: true)
    }
}

extension UICollectionView {
    // The view when any of it shows inside the area not covered by bars, banners or the composer.
    func shown(_ view: UIView?) -> UIView? {
        guard let view, view.window != nil, view.convert(view.bounds, to: self).intersects(bounds.inset(by: adjustedContentInset)) else { return nil }
        return view
    }

    // A picture of the cell fades where it was, after the cell itself has gone.
    func fadeOutCell(at path: IndexPath?) {
        guard let path, let cell = cellForItem(at: path), let ghost = cell.snapshotView(afterScreenUpdates: false) else { return }
        ghost.frame = cell.frame
        ghost.isUserInteractionEnabled = false
        addSubview(ghost)
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut]) { ghost.alpha = 0 } completion: { _ in ghost.removeFromSuperview() }
    }
}

final class LoadingEarlierCell: UICollectionViewCell {
    static let label = "Loading earlier messages"
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let text = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        spinner.hidesWhenStopped = false
        spinner.color = .secondaryLabel
        text.text = Self.label + "…"
        text.font = .preferredFont(forTextStyle: .footnote)
        text.adjustsFontForContentSizeCategory = true
        text.textColor = .secondaryLabel
        text.numberOfLines = 0
        text.textAlignment = .center
        let row = UIStackView(arrangedSubviews: [spinner, text])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        let height = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        NSLayoutConstraint.activate([
            height,
            row.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            row.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            row.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.leadingAnchor, constant: 16),
            row.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 8),
        ])
        isAccessibilityElement = true
        accessibilityLabel = Self.label
        accessibilityTraits = [.updatesFrequently]
        accessibilityIdentifier = "timeline.loadingEarlier"
        spinner.startAnimating()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func startAnimating() { spinner.startAnimating() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { spinner.startAnimating() }
    }
}

@MainActor
final class MessageTextView: UITextView {
    var rotorLink: (() -> Void)?

    override func accessibilityActivate() -> Bool {
        guard let rotorLink else { return super.accessibilityActivate() }
        rotorLink()
        return true
    }

    override func accessibilityElementDidLoseFocus() {
        super.accessibilityElementDidLoseFocus()
        rotorLink = nil
    }

    // Hit-tested through UITextInput, never the layout manager, which would switch the view to TextKit 1. A few points
    // of slop around each line make small links easy to hit.
    func link(at point: CGPoint, among links: [DetectedLink]) -> (url: URL, line: CGRect)? {
        guard bounds.contains(point) else { return nil }
        for link in links {
            guard let start = position(from: beginningOfDocument, offset: link.range.location),
                  let end = position(from: start, offset: link.range.length), let range = textRange(from: start, to: end) else { continue }
            let lines = selectionRects(for: range).map(\.rect).filter { !$0.isEmpty }
            if let hit = lines.first(where: { $0.insetBy(dx: -4, dy: -4).contains(point) }) { return (link.url, hit) }
        }
        return nil
    }

    private lazy var selectionMenu: UIEditMenuInteraction = {
        let interaction = UIEditMenuInteraction(delegate: nil)
        addInteraction(interaction)
        return interaction
    }()

    func presentSelectionMenu() {
        guard let selectedTextRange else { return }
        let rect = firstRect(for: selectedTextRange)
        selectionMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: rect.midX, y: rect.minY)))
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            selectionMenu.dismissMenu()
            selectedRange = NSRange(location: 0, length: 0)
            isSelectable = false
            isUserInteractionEnabled = false
        }
        return resigned
    }
}

// It never recognizes, so it blocks nothing.
final class TouchGate: UIGestureRecognizer {
    private let down: (CGPoint) -> Void
    private let up: () -> Void

    init(down: @escaping (CGPoint) -> Void, up: @escaping () -> Void) {
        self.down = down
        self.up = up
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first, let view { down(touch.location(in: view)) }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    // Also reached when another recognizer wins and UIKit fails this one: the touch is spoken for either way.
    override func reset() { up() }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

// A horizontal message action must not start vertical scrolling or keyboard dismissal.
@MainActor
final class ConversationCollectionView: UICollectionView {
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer {
            let velocity = panGestureRecognizer.velocity(in: self)
            if abs(velocity.x) > abs(velocity.y) * 1.5 { return false }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

// The band behind a message a jump lands on, which fades as the Mac's row tint does; the bubble keeps its colours.
@MainActor
final class TimelineHighlightView: UIView {
    var strength: CGFloat = 0.15

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        alpha = 0
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ shown: Bool, animated: Bool) {
        layer.removeAllAnimations()
        backgroundColor = AccentTheme.current.tint.withAlphaComponent(strength)
        guard !shown, animated, alpha > 0, !UIAccessibility.isReduceMotionEnabled else {
            alpha = shown ? 1 : 0
            return
        }
        UIView.animate(withDuration: 0.6, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { self.alpha = 0 }
    }
}

// A jump looks for its message in `history`, and only while the timeline still shows that chat and account.
@MainActor
struct TimelineQuoteJump {
    weak var history: (any TimelineHistory)?
    var chatID = ""
    var accountID: String?
    var onStart: () -> Void = {}
    var search: Task<Void, Never>?
    // Set while the scroll to the message animates.
    var scrollTarget: String?
    var highlightedID: String?
    // Set from the jump button until the list it asks for is on screen.
    var focusesList = false
    var highlightEnd: Task<Void, Never>? { didSet { oldValue?.cancel() } }
}

extension UILabel {
    // A quote without an author drops the line; inside a stack view a hidden label takes no space.
    func showText(_ text: String?) {
        self.text = text
        isHidden = text?.isEmpty ?? true
    }
}

extension UIColor {
    static var incomingBubble: UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.149, green: 0.149, blue: 0.165, alpha: 1) : .secondarySystemBackground }
    }
}

@MainActor
final class TypingIndicatorCell: UICollectionViewCell {
    private let author = UILabel()
    private let bubble = UIView()
    private let dots = (0..<3).map { _ in UIView() }
    private lazy var authorHeight = author.heightAnchor.constraint(equalToConstant: 0)
    private lazy var bubbleTop = bubble.topAnchor.constraint(equalTo: author.bottomAnchor)

    override init(frame: CGRect) {
        super.init(frame: frame)
        author.translatesAutoresizingMaskIntoConstraints = false
        author.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13, weight: .semibold))
        author.adjustsFontForContentSizeCategory = true
        author.lineBreakMode = .byTruncatingTail
        author.isAccessibilityElement = false
        contentView.addSubview(author)
        bubble.translatesAutoresizingMaskIntoConstraints = false
        bubble.backgroundColor = .incomingBubble
        bubble.cornerConfiguration = .corners(topLeftRadius: .fixed(20), topRightRadius: .fixed(20), bottomLeftRadius: .fixed(6), bottomRightRadius: .fixed(20))
        bubble.isAccessibilityElement = true
        bubble.accessibilityIdentifier = "typingIndicator"
        contentView.addSubview(bubble)
        let row = UIStackView(arrangedSubviews: dots)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.spacing = 5
        for dot in dots {
            dot.backgroundColor = .secondaryLabel
            dot.layer.cornerRadius = 4
            dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
            dot.heightAnchor.constraint(equalToConstant: 8).isActive = true
        }
        bubble.addSubview(row)
        NSLayoutConstraint.activate([
            author.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            author.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 13),
            author.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -16),
            bubbleTop,
            bubble.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            bubble.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            bubble.heightAnchor.constraint(equalToConstant: 40),
            row.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -16),
            row.centerYAnchor.constraint(equalTo: bubble.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ typing: TimelineTyping) {
        author.text = typing.author
        author.textColor = AvatarPalette.textColor(for: typing.colorKey)
        author.isHidden = typing.author == nil
        authorHeight.isActive = typing.author == nil
        bubbleTop.constant = typing.author == nil ? 0 : 3
        bubble.accessibilityLabel = typing.accessibilityLabel
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { startDots() }
    }

    func startDots() {
        let now = CACurrentMediaTime()
        for (index, dot) in dots.enumerated() {
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0.35, 1, 0.35, 0.35]
            let group = CAAnimationGroup()
            group.animations = [fade]
            if !UIAccessibility.isReduceMotionEnabled {
                let lift = CAKeyframeAnimation(keyPath: "transform.translation.y")
                lift.values = [0, -3, 0, 0]
                group.animations?.append(lift)
            }
            for case let animation as CAKeyframeAnimation in group.animations ?? [] {
                animation.keyTimes = [0, 0.22, 0.44, 1]
                animation.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 3)
            }
            group.duration = 1.2
            group.repeatCount = .infinity
            group.beginTime = now + Double(index) * 0.16
            group.fillMode = .backwards
            // Kept across a trip to the background, which otherwise strips running animations.
            group.isRemovedOnCompletion = false
            dot.layer.add(group, forKey: "typing")
        }
    }

    func animateIn() {
        let views = [bubble, author]
        views.forEach { $0.alpha = 0 }
        let grows = !UIAccessibility.isReduceMotionEnabled
        if grows { bubble.transform = CGAffineTransform(translationX: -8, y: 5).scaledBy(x: 0.7, y: 0.7) }
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.75, initialSpringVelocity: 0, options: [.allowUserInteraction]) {
            views.forEach { $0.alpha = 1 }
            self.bubble.transform = .identity
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        bubble.layer.removeAllAnimations()
        bubble.transform = .identity
        bubble.alpha = 1
        author.alpha = 1
    }
}

// Lets UIKit code find what SwiftUI built around a control. The anchor reports itself when it joins a window, never on
// an update: an `.id` rebuild makes the new anchor and then updates the departing one, which would otherwise report
// last and leave nothing once it is freed.
struct FieldAnchor: UIViewRepresentable {
    let onPlaced: (UIView) -> Void

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.onPlaced = onPlaced
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) { view.onPlaced = onPlaced }

    final class AnchorView: UIView {
        var onPlaced: (UIView) -> Void = { _ in }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { onPlaced(self) }
        }
    }
}

extension UIBezierPath {
    static func bubble(in rect: CGRect, corners: BubbleMediaCorners) -> UIBezierPath {
        let path = UIBezierPath()
        func arc(_ corner: CGFloat, _ x: (CGFloat) -> CGFloat, _ y: (CGFloat) -> CGFloat, from start: CGFloat) {
            let radius = min(corner, rect.height / 2)
            path.addArc(withCenter: CGPoint(x: x(radius), y: y(radius)), radius: radius, startAngle: start, endAngle: start + .pi / 2, clockwise: true)
        }
        arc(corners.topTrailing, { rect.maxX - $0 }, { rect.minY + $0 }, from: -.pi / 2)
        arc(corners.bottomTrailing, { rect.maxX - $0 }, { rect.maxY - $0 }, from: 0)
        arc(corners.bottomLeading, { rect.minX + $0 }, { rect.maxY - $0 }, from: .pi / 2)
        arc(corners.topLeading, { rect.minX + $0 }, { rect.minY + $0 }, from: .pi)
        path.close()
        return path
    }
}

extension UICornerConfiguration {
    static func bubbleMedia(_ corners: BubbleMediaCorners) -> UICornerConfiguration {
        .corners(topLeftRadius: .fixed(corners.topLeading), topRightRadius: .fixed(corners.topTrailing),
                 bottomLeftRadius: .fixed(corners.bottomLeading), bottomRightRadius: .fixed(corners.bottomTrailing))
    }
}

// The user's own reaction looks like anyone else's; the message's VoiceOver label says "including you".
@MainActor
final class ReactionPill: UIView {
    static let height: CGFloat = 24
    // Reaches into the footer's bottom padding only, so the pill never covers the time row at any text size.
    static let hang: CGFloat = 4
    // The part of the pill below the bubble, plus 6pt, so it never meets the next message.
    static let roomBelowBubble = height - hang + 6

    private let onTap: (() -> Void)?
    let isOverflow: Bool

    convenience init(_ reaction: TimelineReaction, onTap: (() -> Void)?) {
        self.init(emoji: reaction.emoji, count: reaction.count > 1 ? "\(reaction.count)" : nil, onTap: onTap)
    }

    convenience init(overflow hidden: Int) {
        self.init(emoji: nil, count: "+\(hidden)", onTap: nil)
    }

    private init(emoji text: String?, count number: String?, onTap: (() -> Void)?) {
        self.onTap = onTap
        isOverflow = text == nil
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isAccessibilityElement = false
        if onTap != nil { addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped))) }
        // White in light mode; in dark mode a raised grey, so the pill still reads where it hangs over the black canvas.
        // The border is the canvas colour, cutting the pill out of the bubble it overlaps.
        backgroundColor = .tertiarySystemBackground
        layer.cornerRadius = Self.height / 2
        layer.borderWidth = 1.5
        layer.shadowOpacity = 0.14
        layer.shadowRadius = 1.5
        layer.shadowOffset = CGSize(width: 0, height: 1)
        let emoji = UILabel()
        emoji.font = .systemFont(ofSize: 14)
        emoji.text = text
        emoji.isHidden = text == nil
        let count = UILabel()
        count.font = .systemFont(ofSize: 12, weight: .semibold)
        count.textColor = .label
        count.text = number
        count.isHidden = number == nil
        let stack = UIStackView(arrangedSubviews: [emoji, count])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.spacing = 3
        stack.alignment = .center
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        applyColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (pill: ReactionPill, _: UITraitCollection) in pill.applyColors() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapped() { onTap?() }

    private func applyColors() {
        layer.borderColor = UIColor.systemBackground.cgColor
        layer.shadowColor = UIColor.black.cgColor
    }
}
