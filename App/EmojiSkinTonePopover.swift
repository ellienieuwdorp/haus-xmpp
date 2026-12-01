import UIKit

// Covers the picker while the tones are up: a tap outside the capsule closes it. The long press that opened it keeps
// its touch, so dragging across the capsule and releasing picks the option under the finger.
final class EmojiSkinTonePopover: UIView {
    private static let option: CGFloat = 44
    private let capsule = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let options: [EmojiCatalog.Entry]
    private var buttons: [UIButton] = []
    private let choose: (EmojiCatalog.Entry) -> Void
    private let close: () -> Void
    private var highlighted: Int?
    private let selection = UISelectionFeedbackGenerator()

    init(options: [EmojiCatalog.Entry], frame: CGRect, choose: @escaping (EmojiCatalog.Entry) -> Void, close: @escaping () -> Void) {
        self.options = options
        self.choose = choose
        self.close = close
        super.init(frame: frame)
        capsule.cornerConfiguration = .capsule()
        capsule.bounds.size = CGSize(width: 8 + CGFloat(options.count) * Self.option, height: Self.option + 8)
        for (index, option) in options.enumerated() {
            var config = UIButton.Configuration.plain()
            var title = AttributedString(option.emoji)
            title.font = .systemFont(ofSize: 30)
            config.attributedTitle = title
            config.contentInsets = .zero
            config.background.cornerRadius = Self.option / 2
            let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.choose(option) })
            button.frame = CGRect(x: 4 + CGFloat(index) * Self.option, y: 4, width: Self.option, height: Self.option)
            button.accessibilityLabel = option.name
            button.accessibilityIdentifier = option.emoji
            capsule.contentView.addSubview(button)
            buttons.append(button)
        }
        addSubview(capsule)
        accessibilityViewIsModal = true
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tappedOutside(_:))))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // Above the cell, inside the margins; below it when there is no room above.
    func show(above cell: CGRect, reduceMotion: Bool) {
        let size = capsule.bounds.size
        let x = min(max(cell.midX - size.width / 2, 8), bounds.width - 8 - size.width)
        let above = cell.minY - 8 - size.height
        let y = above >= safeAreaInsets.top + 8 ? above : cell.maxY + 8
        capsule.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
        selection.prepare()
        UIAccessibility.post(notification: .screenChanged, argument: buttons.first)
        guard !reduceMotion else { return }
        capsule.alpha = 0
        capsule.transform = CGAffineTransform(translationX: 0, y: 12).scaledBy(x: 0.85, y: 0.85)
        UIView.animate(springDuration: 0.3, bounce: 0.2) {
            self.capsule.alpha = 1
            self.capsule.transform = .identity
        }
    }

    // A point in this view's coordinates; above or below the capsule still counts for its column.
    func track(_ point: CGPoint) {
        let local = capsule.convert(point, from: self)
        let inside = local.x >= 0 && local.x < capsule.bounds.width && abs(local.y - capsule.bounds.midY) < capsule.bounds.height
        let index = inside ? min(options.count - 1, max(0, Int((local.x - 4) / Self.option))) : nil
        guard index != highlighted else { return }
        highlighted = index
        for (candidate, button) in buttons.enumerated() {
            button.configuration?.background.backgroundColor = candidate == index ? UIColor.label.withAlphaComponent(0.12) : .clear
        }
        if index != nil { selection.selectionChanged() }
    }

    // The option under the finger when it lifted; otherwise the popover closes.
    func release() {
        guard let highlighted else { close(); return }
        choose(options[highlighted])
    }

    @objc private func tappedOutside(_ tap: UITapGestureRecognizer) {
        guard !capsule.frame.contains(tap.location(in: self)) else { return }
        close()
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }
}
