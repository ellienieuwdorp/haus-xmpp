import UIKit

// Edits the message menu's six quick reactions on a working copy: Done saves it, Reset puts the defaults in it and
// swiping the sheet away discards it.
final class QuickReactionsEditor: UIViewController {
    private static let stripHeight: CGFloat = 52
    private static let wiggleKey = "wiggle"

    private var emoji = ReactionEmojiMemory.quickReactions()
    private lazy var strip = ReactionStrip(emoji, selected: [], enabled: true, height: Self.stripHeight, react: { _ in })
    private let caption = UILabel()
    private var editingSlot: Int?
    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    static func inNavigation() -> UINavigationController {
        let navigation = UINavigationController(rootViewController: QuickReactionsEditor())
        navigation.modalPresentationStyle = .pageSheet
        return navigation
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Quick reactions"
        view.backgroundColor = .systemGroupedBackground
        view.accessibilityIdentifier = "quickReactionsEditor"
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "Reset", primaryAction: UIAction { [weak self] _ in self?.reset() })
        let done = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.save() })
        done.style = .prominent
        // Presented from UIKit, outside the SwiftUI tint.
        done.tintColor = AccentTheme.current.tint
        navigationItem.rightBarButtonItem = done
        for (index, button) in strip.buttons.enumerated() {
            show(emoji[index], on: button)
            button.addAction(UIAction { [weak self] _ in self?.edit(index) }, for: .primaryActionTriggered)
        }
        caption.text = "Tap an emoji to replace it."
        caption.font = .preferredFont(forTextStyle: .footnote)
        caption.adjustsFontForContentSizeCategory = true
        caption.textColor = .secondaryLabel
        caption.textAlignment = .center
        caption.numberOfLines = 0
        for part in [strip, caption] as [UIView] {
            part.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(part)
        }
        NSLayoutConstraint.activate([
            strip.widthAnchor.constraint(equalToConstant: strip.bounds.width),
            strip.heightAnchor.constraint(equalToConstant: strip.bounds.height),
            strip.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            strip.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 32),
            caption.topAnchor.constraint(equalTo: strip.bottomAnchor, constant: 14),
            caption.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            caption.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The message menu below is a window subview, not a presenter UIKit would hide from VoiceOver.
        navigationController?.presentationController?.containerView?.accessibilityViewIsModal = true
    }

    private func show(_ emoji: String, on button: UIButton) {
        var title = AttributedString(emoji)
        title.font = .systemFont(ofSize: 26)
        button.configuration?.attributedTitle = title
        button.accessibilityIdentifier = emoji
        button.accessibilityLabel = "Replace \(TimelineReaction.name(for: emoji))"
    }

    private func edit(_ slot: Int) {
        guard editingSlot == nil, presentedViewController == nil else { return }
        editingSlot = slot
        focus(slot)
        let picker = EmojiPickerSheet(onMessage: [], selected: [], picksQuickReaction: true) { [weak self] in self?.replace(slot, with: $0) }
        picker.cancel = { [weak self] in self?.endEditing() }
        present(picker, animated: true)
    }

    // A pick already in another slot trades places with the one it replaces.
    private func replace(_ slot: Int, with pick: String) {
        var next = emoji
        if let other = next.firstIndex(of: pick) { next[other] = next[slot] }
        next[slot] = pick
        apply(next)
        endEditing()
    }

    private func endEditing() {
        editingSlot = nil
        focus(nil)
    }

    private func reset() {
        guard editingSlot == nil else { return }
        apply(ReactionEmojiMemory.quickDefaults)
    }

    private func save() {
        ReactionEmojiMemory.setQuickReactions(emoji)
        dismiss(animated: true)
    }

    private func apply(_ next: [String]) {
        for (index, button) in strip.buttons.enumerated() where next[index] != emoji[index] {
            UIView.transition(with: button, duration: reduceMotion ? 0 : 0.2, options: .transitionCrossDissolve) { self.show(next[index], on: button) }
        }
        emoji = next
    }

    // The slot being replaced grows and wiggles while the others recede; nil puts every slot back.
    private func focus(_ slot: Int?) {
        let changes = { [strip] in
            for (index, button) in strip.buttons.enumerated() {
                let scale: CGFloat = slot == nil ? 1 : index == slot ? 1.3 : 0.8
                button.transform = CGAffineTransform(scaleX: scale, y: scale)
                button.alpha = slot == nil || index == slot ? 1 : 0.3
            }
        }
        strip.buttons.forEach { $0.layer.removeAnimation(forKey: Self.wiggleKey) }
        if reduceMotion {
            UIView.animate(withDuration: 0.2, animations: changes)
            return
        }
        UIView.animate(springDuration: 0.35, bounce: 0.3, animations: changes)
        guard let slot else { return }
        // Additive, so the rotation turns the grown slot without replacing its scale.
        let wiggle = CABasicAnimation(keyPath: "transform.rotation.z")
        wiggle.fromValue = -0.08
        wiggle.toValue = 0.08
        wiggle.duration = 0.13
        wiggle.autoreverses = true
        wiggle.repeatCount = .infinity
        wiggle.isAdditive = true
        wiggle.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        strip.buttons[slot].layer.add(wiggle, forKey: Self.wiggleKey)
    }
}
