import AppKit
import SwiftUI

struct MacCropTools: View {
    let state: PhotoEditState
    private static let shapes: [(name: String, ratio: CGFloat)] = [("4:3", 4.0 / 3), ("16:9", 16.0 / 9)]

    var body: some View {
        Group {
            Button("Rotate", systemImage: "rotate.left") { state.rotate() }
                .keyboardShortcut("r", modifiers: .command).help("Rotate").accessibilityIdentifier("editorRotate")
            Button("Mirror", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") { state.mirror() }
                .help("Mirror").accessibilityIdentifier("editorMirror")
            Menu("Aspect ratio", systemImage: "aspectratio") {
                Button("Original") { state.shape(nil) }
                Button("Square") { state.shape(1) }
                ForEach(Self.shapes, id: \.name) { shape in
                    let upright = !state.isLandscape
                    Button(upright ? String(shape.name.split(separator: ":").reversed().joined(separator: ":")) : shape.name) {
                        state.shape(upright ? 1 / shape.ratio : shape.ratio)
                    }
                }
            }
            .fixedSize().help("Aspect ratio").accessibilityIdentifier("editorShape")
            Button("Reset", systemImage: "arrow.counterclockwise") { state.reset() }.disabled(state.isUncut)
                .help("Reset").accessibilityIdentifier("cropReset")
        }
        .labelStyle(.iconOnly)
    }
}

struct MacStraightenSlider: View {
    let state: PhotoEditState
    @State private var dragging = false

    var body: some View {
        HStack(spacing: 10) {
            Slider(value: Binding(get: { state.angle }, set: turn), in: -ImageEdit.steepest...ImageEdit.steepest) {
                Text("Straighten")
            } onEditingChanged: { editing in
                if editing { state.record() }
                dragging = editing
            }
            .frame(maxWidth: 320)
            .accessibilityValue("\(Int(state.angle.rounded())) degrees")
            Text("\(Int(state.angle.rounded()))°").monospacedDigit().frame(width: 36, alignment: .trailing).accessibilityHidden(true)
        }
    }

    // A key press changes the value without an editing session of its own.
    private func turn(to degrees: Double) {
        if !dragging { state.record() }
        // Level is easy to find again.
        state.straighten(to: abs(degrees) < 0.75 ? 0 : degrees)
    }
}

struct MacCropStage: NSViewRepresentable {
    let state: PhotoEditState

    func makeNSView(context: Context) -> MacCropStageView { MacCropStageView(state: state) }

    func updateNSView(_ view: MacCropStageView, context: Context) {}
}

// The mouse drags the frame's edges or the picture, a trackpad moves and pinches the picture, a wheel zooms it, and the
// arrow keys move the crop. Positions are in this view, which stays still.
final class MacCropStageView: NSView {
    private static let reach: CGFloat = 14
    private static let inset: CGFloat = 24
    private let stage: CropStage

    init(state: PhotoEditState) {
        stage = CropStage(state: state)
        super.init(frame: .zero)
        wantsLayer = true
        stage.reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        layer?.addSublayer(stage.layer)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self))
        setAccessibilityRole(.group)
        setAccessibilityLabel("Crop")
        for part in [(handle: CropHandle.body, label: "Crop")] + CropStage.edges {
            addSubview(MacCropElement(stage: stage, handle: part.handle, label: part.label))
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill() }

    override func layout() {
        super.layout()
        stage.layout(bounds: bounds, rest: bounds.insetBy(dx: Self.inset, dy: Self.inset))
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        stage.layer.contentsScale = window?.backingScaleFactor ?? 2
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        stage.begin([point(event)], reach: Self.reach)
    }

    override func mouseDragged(with event: NSEvent) { stage.move([point(event)]) }

    override func mouseUp(with event: NSEvent) {
        stage.end()
        point(at: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.hasPreciseScrollingDeltas else {
            stage.scroll(by: .zero, zoom: 1 + event.scrollingDeltaY * 0.05, at: point(event))
            return stage.endScroll()
        }
        // The picture stops with the fingers rather than coasting past what they aimed at.
        guard event.momentumPhase.isEmpty else { return }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) { return stage.endScroll() }
        stage.scroll(by: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY), at: point(event))
    }

    override func magnify(with event: NSEvent) {
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) { return stage.endScroll() }
        stage.scroll(by: .zero, zoom: 1 + event.magnification, at: point(event))
    }

    override func keyDown(with event: NSEvent) {
        let part: CGFloat = event.modifierFlags.contains(.shift) ? 0.1 : 0.01
        switch event.specialKey {
        case .leftArrow: stage.nudge(-part, 0)
        case .rightArrow: stage.nudge(part, 0)
        case .upArrow: stage.nudge(0, -part)
        case .downArrow: stage.nudge(0, part)
        default:
            switch event.charactersIgnoringModifiers {
            case "+", "=": stage.step(.body, by: 1)
            case "-": stage.step(.body, by: -1)
            default: super.keyDown(with: event)
            }
        }
    }

    override func mouseMoved(with event: NSEvent) { point(at: event) }
    override func cursorUpdate(with event: NSEvent) { point(at: event) }

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    private func point(at event: NSEvent) {
        let cursor: NSCursor = switch stage.handle(at: point(event), reach: Self.reach) {
        case .topLeading: .frameResize(position: .topLeft, directions: .all)
        case .top: .frameResize(position: .top, directions: .all)
        case .topTrailing: .frameResize(position: .topRight, directions: .all)
        case .trailing: .frameResize(position: .right, directions: .all)
        case .bottomTrailing: .frameResize(position: .bottomRight, directions: .all)
        case .bottom: .frameResize(position: .bottom, directions: .all)
        case .bottomLeading: .frameResize(position: .bottomLeft, directions: .all)
        case .leading: .frameResize(position: .left, directions: .all)
        case .body: .openHand
        }
        cursor.set()
    }
}

// Takes no clicks; it only gives VoiceOver something to land on and adjust.
private final class MacCropElement: NSView {
    private let stage: CropStage
    private let handle: CropHandle

    init(stage: CropStage, handle: CropHandle, label: String) {
        self.stage = stage
        self.handle = handle
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func accessibilityFrame() -> NSRect {
        guard let superview, let window else { return .zero }
        return window.convertToScreen(superview.convert(stage.target(of: handle), to: nil))
    }
    override func accessibilityValue() -> Any? { stage.value(of: handle) }
    override func accessibilityPerformIncrement() -> Bool { stage.step(handle, by: 1); return true }
    override func accessibilityPerformDecrement() -> Bool { stage.step(handle, by: -1); return true }
}
