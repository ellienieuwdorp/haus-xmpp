import SwiftUI
import UIKit

struct StraightenDial: UIViewRepresentable {
    let state: PhotoEditState

    func makeUIView(context: Context) -> StraightenDialView { StraightenDialView(state: state) }

    func updateUIView(_ view: StraightenDialView, context: Context) { view.show(state.angle) }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: StraightenDialView, context: Context) -> CGSize? {
        CGSize(width: min(proposal.width ?? 280, 320), height: 58)
    }
}

// A ruler of degrees under a fixed pointer. The ruler is one layer that slides, so a turn redraws nothing but the number.
final class StraightenDialView: UIView {
    private static let step = 3
    private static let spacing: CGFloat = 5
    private let state: PhotoEditState
    private let number = UILabel()
    private let slot = UIView()
    private let ruler = UIView()
    private let pointer = UIView()
    private let fade = CAGradientLayer()
    private let haptics = UISelectionFeedbackGenerator()
    private var drag: (x: CGFloat, angle: Double, recorded: Bool)?
    private var angle = 0.0

    init(state: PhotoEditState) {
        self.state = state
        super.init(frame: .zero)
        number.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        number.textColor = .white
        number.textAlignment = .center
        pointer.backgroundColor = .systemYellow
        pointer.layer.cornerRadius = 1
        let most = Int(ImageEdit.steepest)
        for degree in stride(from: -most, through: most, by: Self.step) {
            let tick = UIView(frame: CGRect(x: CGFloat(degree) * Self.spacing - 0.5, y: 0, width: 1, height: degree % 15 == 0 ? 16 : 10))
            tick.backgroundColor = UIColor.white.withAlphaComponent(degree % 15 == 0 ? 1 : 0.5)
            ruler.addSubview(tick)
        }
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.colors = [UIColor.clear, .white, .white, .clear].map(\.cgColor)
        fade.locations = [0, 0.25, 0.75, 1]
        slot.layer.mask = fade
        slot.addSubview(ruler)
        for view in [number, slot, pointer] {
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = "Straighten"
        accessibilityIdentifier = "straightenDial"
        show(state.angle)
        let reset = UITapGestureRecognizer(target: self, action: #selector(level))
        reset.numberOfTapsRequired = 2
        reset.cancelsTouchesInView = false
        addGestureRecognizer(reset)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ degrees: Double) {
        angle = degrees
        let whole = Int(degrees.rounded())
        number.text = "\(whole)°"
        number.textColor = whole == 0 ? .white : .systemYellow
        accessibilityValue = "\(whole) degrees"
        place()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        number.frame = CGRect(x: 0, y: 2, width: bounds.width, height: 20)
        slot.frame = CGRect(x: 0, y: 28, width: bounds.width, height: 24)
        pointer.frame = CGRect(x: bounds.midX - 1, y: 24, width: 2, height: 22)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = slot.bounds
        CATransaction.commit()
        place()
    }

    private func place() { ruler.frame.origin = CGPoint(x: bounds.midX - CGFloat(angle) * Self.spacing, y: 2) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard drag == nil, let x = touches.first?.location(in: self).x else { return }
        haptics.prepare()
        drag = (x, angle, false)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let drag, let x = touches.first?.location(in: self).x else { return }
        if !drag.recorded {
            state.record()
            self.drag?.recorded = true
        }
        turn(to: drag.angle - Double((x - drag.x) / Self.spacing))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { drag = nil }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { drag = nil }

    private func turn(to degrees: Double) {
        let next = min(max(-ImageEdit.steepest, degrees), ImageEdit.steepest)
        guard next != angle else { return }
        if Int(next) / Self.step != Int(angle) / Self.step || (next > 0) != (angle > 0) { haptics.selectionChanged() }
        // Level is easy to come back to.
        let settled = abs(next) < 0.4 ? 0 : next
        state.straighten(to: settled)
        show(settled)
    }

    @objc private func level() {
        guard state.angle != 0 else { return }
        state.record()
        state.straighten(to: 0)
        show(0)
    }

    override func accessibilityIncrement() { state.record(); turn(to: (angle + 1).rounded()) }
    override func accessibilityDecrement() { state.record(); turn(to: (angle - 1).rounded()) }
}
