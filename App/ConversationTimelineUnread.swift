import UIKit

extension TimelineViewport {
    // A row is read once its end is on screen, or once it reaches into the screen's upper half, as a tall one may never end on it.
    func reads(_ row: CGRect) -> Bool {
        let end = offset + height - insetBottom
        return row.maxY <= end + 0.5 || row.minY <= end - visibleHeight / 2
    }
}

// Above the chat's first unread message and in its cell, between the day header and the bubble.
@MainActor
final class UnreadDividerView: UIView {
    private static let gap: CGFloat = 8
    private let label = UILabel()
    private var placement: [NSLayoutConstraint] = []

    init(in content: UIView, below header: UIView, above message: UIView) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        label.text = "Unread Messages"
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.numberOfLines = 0
        label.accessibilityTraits = .header
        label.accessibilityIdentifier = "unreadDivider"
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        content.addSubview(self)
        let leading = hairline(), trailing = hairline()
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: topAnchor), label.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            leading.leadingAnchor.constraint(equalTo: leadingAnchor),
            leading.trailingAnchor.constraint(equalTo: label.leadingAnchor, constant: -10),
            trailing.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 10),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor),
            leading.widthAnchor.constraint(greaterThanOrEqualToConstant: 12),
        ])
        placement = [topAnchor.constraint(equalTo: header.bottomAnchor, constant: Self.gap),
                     message.topAnchor.constraint(equalTo: bottomAnchor, constant: Self.gap)]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // `spacing` is what holds the header and the message together without a divider between them.
    func show(_ shown: Bool, insteadOf spacing: NSLayoutConstraint) {
        isHidden = !shown
        NSLayoutConstraint.deactivate(shown ? [spacing] : placement)
        NSLayoutConstraint.activate(shown ? placement : [spacing])
    }

    private func hairline() -> UIView {
        let line = UIView()
        line.backgroundColor = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        NSLayoutConstraint.activate([
            line.heightAnchor.constraint(equalToConstant: 1 / max(1, traitCollection.displayScale)),
            line.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        return line
    }
}
