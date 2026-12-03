import UIKit

final class LimitedAccessRow: UIView {
    var onSelectMore: () -> Void = {}
    var onSettings: () -> Void = {}
    var onLongPress: (UIView) -> Void = { _ in }
    private lazy var collapse = heightAnchor.constraint(equalToConstant: 0)
    private weak var selectMore: UIButton?
    var collapsed = false { didSet { collapse.isActive = collapsed } }

    // Drawn as a small capsule but hit-testable 44 pt tall: the row extends 8 pt above and below its bounds.
    private static let reach: CGFloat = 8

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        !collapsed && bounds.insetBy(dx: 0, dy: -Self.reach).contains(point)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, self.point(inside: point, with: event) else { return nil }
        if let selectMore, selectMore.convert(selectMore.bounds, to: self).insetBy(dx: 0, dy: -Self.reach).contains(point) { return selectMore }
        return super.hitTest(point, with: event)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let label = UILabel()
        label.text = "You've given access to a selection of photos."
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        // Always one line: the text shrinks to fit instead of wrapping.
        label.numberOfLines = 1
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.5
        var configuration = UIButton.Configuration.glass()
        configuration.title = "Select More"
        configuration.buttonSize = .small
        configuration.cornerStyle = .capsule
        let selectMore = UIButton(configuration: configuration)
        self.selectMore = selectMore
        selectMore.tintColor = .label
        selectMore.accessibilityIdentifier = "selectMorePhotos"
        selectMore.addAction(UIAction { [weak self] _ in self?.onSelectMore() }, for: .primaryActionTriggered)
        // A tap adds photos straight away; the settings route stays one long press (or VoiceOver action) away.
        // UIKit would build a menu from a collection view in the keyboard window, where a scroll view can crash iOS 27.
        selectMore.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(longPressed)))
        selectMore.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Change Settings") { [weak self] _ in self?.onSettings(); return true },
        ]
        selectMore.setContentHuggingPriority(.required, for: .horizontal)
        selectMore.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [label, selectMore])
        row.spacing = 12
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        let fill = row.bottomAnchor.constraint(equalTo: bottomAnchor)
        fill.priority = .defaultHigh
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            fill,
        ])
    }

    @objc private func longPressed(_ press: UILongPressGestureRecognizer) {
        guard press.state == .began, let selectMore else { return }
        onLongPress(selectMore)
    }

    // Anchored in the app window, at the panel's top edge: a rect converted from the panel's own window can come back null.
    static func settingsDialog(over view: UIView, pointingAt x: CGFloat, closed: @escaping (_ changesSettings: Bool) -> Void) -> UIAlertController {
        let dialog = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        dialog.addAction(UIAlertAction(title: "Change Settings", style: .default) { _ in closed(true) })
        dialog.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in closed(false) })
        let popover = dialog.popoverPresentationController
        popover?.sourceView = view
        popover?.sourceRect = CGRect(x: x, y: view.keyboardLayoutGuide.layoutFrame.minY, width: 1, height: 1)
        // Below the anchor it would open behind the panel.
        popover?.permittedArrowDirections = .down
        return dialog
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
