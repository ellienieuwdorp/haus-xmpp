import UIKit

extension TimelineViewport {
    @MainActor init(_ scrollView: UIScrollView) {
        self.init(offset: scrollView.contentOffset.y, height: scrollView.bounds.height, contentHeight: scrollView.contentSize.height,
                  insetTop: scrollView.adjustedContentInset.top, insetBottom: scrollView.adjustedContentInset.bottom)
    }

    func reads(_ row: CGRect) -> Bool {
        let top = offset + insetTop
        return TimelineScrollPolicy.reads((row.minY - top, row.maxY - top), visibleHeight: visibleHeight)
    }
}

struct TimelineAnchor {
    let id: String
    let distanceFromTop: CGFloat
}

// A filter's rows say nothing about the reader's place in the whole chat, so that is kept and taken back, as on the Mac.
struct TimelineFilterPlace {
    // The keyboard, up for the search and gone after it, moves the list by the change in its bottom inset.
    enum Place { case newest, row(TimelineAnchor, CGFloat) }
    private var kept: Place?
    private var isFiltered = false

    // True as the whole chat comes back.
    mutating func shows(wholeChat: Bool, leaving place: () -> Place?) -> Bool {
        defer { isFiltered = !wholeChat }
        if isFiltered { return wholeChat }
        if !wholeChat { kept = place() }
        return false
    }

    mutating func returns(to place: Place) {
        if isFiltered { kept = place }
    }

    mutating func take() -> Place? {
        guard !isFiltered else { return nil }
        defer { kept = nil }
        return kept
    }
}

// In the cell of the message it introduces, between the day header and the bubble.
@MainActor
final class TimelineDividerView: UIView {
    private static let gap: CGFloat = 8
    private let label = UILabel()
    private var placement: [NSLayoutConstraint] = []

    init(in content: UIView, below header: UIView, above message: UIView) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.numberOfLines = 0
        label.accessibilityTraits = .header
        label.accessibilityIdentifier = "timelineDivider"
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
    func show(_ text: String?, insteadOf spacing: NSLayoutConstraint) {
        let shown = text != nil
        isHidden = !shown
        label.text = text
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
