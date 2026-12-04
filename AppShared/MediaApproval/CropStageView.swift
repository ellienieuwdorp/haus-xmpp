import SwiftUI
import UIKit

struct CropStageSurface: UIViewRepresentable {
    let state: PhotoEditState
    // Where the crop comes to rest, as insets of the safe area.
    let insets: EdgeInsets

    func makeUIView(context: Context) -> CropStageView { CropStageView(state: state) }

    func updateUIView(_ view: CropStageView, context: Context) {
        view.restInsets = UIEdgeInsets(top: insets.top, left: insets.leading, bottom: insets.bottom, right: insets.trailing)
    }
}

// Raw touches in a view that never moves: one finger holds the frame or the picture, two pinch it. No recognizer decides
// who gets a drag, so nothing waits for a threshold or cancels another gesture.
final class CropStageView: UIView {
    private static let reach: CGFloat = 32
    fileprivate let stage: CropStage
    private var fingers: [UITouch] = []
    private let haptics = UIImpactFeedbackGenerator(style: .light)
    private var limited = false
    var restInsets = UIEdgeInsets.zero { didSet { if restInsets != oldValue { setNeedsLayout() } } }

    init(state: PhotoEditState) {
        stage = CropStage(state: state)
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        stage.reducesMotion = UIAccessibility.isReduceMotionEnabled
        stage.layer.contentsScale = traitCollection.displayScale
        layer.addSublayer(stage.layer)
        prepareAccessibility()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        stage.layout(bounds: bounds, rest: rest)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    // The picture may move under the bars and to the screen's edge; a crop comes to rest clear of both.
    private var rest: CGRect { bounds.inset(by: safeAreaInsets).inset(by: restInsets) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard fingers.count < 2 else { return }
        haptics.prepare()
        fingers += touches.prefix(2 - fingers.count)
        stage.begin(points, reach: Self.reach)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard fingers.contains(where: touches.contains) else { return }
        let stopped = stage.move(points)
        if stopped, !limited { haptics.impactOccurred() }
        limited = stopped
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches) }

    private var points: [CGPoint] { fingers.map { $0.location(in: self) } }

    private func lift(_ touches: Set<UITouch>) {
        let before = fingers.count
        fingers.removeAll(where: touches.contains)
        guard fingers.count < before else { return }
        limited = false
        if fingers.isEmpty { stage.end() } else { stage.begin(points, reach: Self.reach) }
    }

    private func prepareAccessibility() {
        accessibilityElements = [CropElement(view: self, handle: .body, label: "Crop")]
            + CropStage.edges.map { CropElement(view: self, handle: $0.handle, label: $0.label) }
    }
}

private final class CropElement: UIAccessibilityElement {
    private weak var view: CropStageView?
    private let handle: CropHandle

    init(view: CropStageView, handle: CropHandle, label: String) {
        self.view = view
        self.handle = handle
        super.init(accessibilityContainer: view)
        accessibilityLabel = label
        accessibilityTraits = .adjustable
        accessibilityIdentifier = handle == .body ? "cropArea" : nil
    }

    override var accessibilityFrame: CGRect {
        get { view.map { UIAccessibility.convertToScreenCoordinates($0.stage.target(of: handle), in: $0) } ?? .zero }
        set {}
    }

    override var accessibilityValue: String? {
        get { view?.stage.value(of: handle) }
        set {}
    }

    override func accessibilityIncrement() { view?.stage.step(handle, by: 1) }
    override func accessibilityDecrement() { view?.stage.step(handle, by: -1) }
}
