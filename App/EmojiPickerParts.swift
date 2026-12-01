import UIKit

// The reaction picker sheet's sections; `results` is the one unsectioned list a search shows.
enum EmojiPickerSection: Hashable {
    case onMessage
    case recents
    case category(EmojiCatalog.Category)
    case results

    var title: String {
        switch self {
        case .onMessage: "On this message"
        case .recents: "Recently used"
        case .category(let category): category.title
        case .results: "Results"
        }
    }

    // The category toolbar's icon; nil for sections it has no button for. Eight buttons are the most that keep 44
    // points each on a 375-point screen, so the sections above the first category share its button.
    var symbol: String? {
        switch self {
        case .category(let category): category.symbol
        case .onMessage, .recents, .results: nil
        }
    }
}

// The same emoji can sit in several sections, so the section is part of its identity.
struct EmojiPickerItem: Hashable {
    let section: EmojiPickerSection
    let entry: EmojiCatalog.Entry
}

final class EmojiCell: UICollectionViewCell {
    private let glyph = UILabel()
    private var selectedReaction = false
    // Built only when VoiceOver asks for them.
    var toneActions: (() -> [UIAccessibilityCustomAction])?

    override init(frame: CGRect) {
        super.init(frame: frame)
        glyph.font = .systemFont(ofSize: 30)
        glyph.textAlignment = .center
        glyph.frame = contentView.bounds
        glyph.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(glyph)
        contentView.layer.cornerCurve = .continuous
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(_ entry: EmojiCatalog.Entry, selected: Bool) {
        glyph.text = entry.emoji
        selectedReaction = selected
        accessibilityIdentifier = entry.emoji
        // A tap toggles: on an emoji already reacted with, it removes the reaction.
        accessibilityLabel = selected ? MessageActionMenu.reactionTitle(entry.emoji, selected: true) : entry.name
        updateBackground()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        contentView.layer.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    override var isHighlighted: Bool {
        didSet { updateBackground() }
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get { toneActions?() }
        set { _ = newValue }
    }

    private func updateBackground() {
        let tint = AccentTheme.current.tint
        contentView.backgroundColor = isHighlighted ? UIColor.label.withAlphaComponent(0.12) : selectedReaction ? tint.withAlphaComponent(0.2) : nil
    }
}

final class EmojiSectionHeader: UICollectionReusableView {
    let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let descriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .footnote).withSymbolicTraits(.traitBold)
        label.font = descriptor.map { UIFontMetrics(forTextStyle: .footnote).scaledFont(for: UIFont(descriptor: $0, size: 13)) }
            ?? .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        label.accessibilityTraits = .header
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

// A glass capsule of icon-only section buttons; the current section's icon takes the accent tint.
final class EmojiCategoryBar: UIVisualEffectView {
    static let height: CGFloat = 52
    private let stack = UIStackView()
    private var buttons: [(section: EmojiPickerSection, button: UIButton)] = []
    private let select: (EmojiPickerSection) -> Void

    init(select: @escaping (EmojiPickerSection) -> Void) {
        self.select = select
        super.init(effect: UIGlassEffect(style: .regular))
        cornerConfiguration = .capsule()
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -2),
            stack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            stack.heightAnchor.constraint(equalToConstant: 44),
        ])
        accessibilityIdentifier = "emojiCategoryBar"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var sections: [EmojiPickerSection] { buttons.map(\.section) }

    func setSections(_ sections: [EmojiPickerSection]) {
        guard sections != self.sections else { return }
        buttons.forEach { $0.button.removeFromSuperview() }
        buttons = sections.compactMap { section in
            guard let symbol = section.symbol else { return nil }
            return (section, makeButton(section, symbol: symbol))
        }
        buttons.forEach { stack.addArrangedSubview($0.button) }
        invalidateIntrinsicContentSize()
    }

    // Sections without a button of their own sit above the first one that has a button.
    func highlight(_ section: EmojiPickerSection?) {
        let shown = section.flatMap { $0.symbol == nil && $0 != .results ? buttons.first?.section : $0 }
        for (candidate, button) in buttons { button.isSelected = candidate == shown }
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: 4 + CGFloat(buttons.count) * 44, height: Self.height)
    }

    private func makeButton(_ section: EmojiPickerSection, symbol: String) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium))
        config.contentInsets = .zero
        let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.select(section) })
        button.configurationUpdateHandler = { button in
            button.configuration?.baseForegroundColor = button.isSelected ? AccentTheme.current.tint : .secondaryLabel
        }
        button.accessibilityLabel = section.title
        return button
    }
}
