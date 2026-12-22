import AppKit

// Eases the knob when the content's height changes under it (a page above, heights landing, an arrival) instead of
// jumping. The easing is an offset fading from where the scroll view puts the knob, so the reader's scrolling still
// moves it at once; only a change of the knob's length starts one, and the display link runs only while an easing does.
final class MacTimelineScroller: NSScroller {
    private static let duration: CFTimeInterval = 0.3

    override class var isCompatibleWithOverlayScrollers: Bool { self == MacTimelineScroller.self }

    private var value: Double = 0
    private var proportion: CGFloat = 0
    private var valueOffset: Double = 0
    private var proportionOffset: CGFloat = 0
    // The scroll view moves the knob, then sets its length.
    private var valueBefore: Double = 0
    private var started: CFTimeInterval = 0
    private var starting = false
    private var link: CADisplayLink?
    private var tracking = false

    override var doubleValue: Double {
        get { super.doubleValue }
        set {
            valueBefore = super.doubleValue
            // The timeline restoring the reader's row in the same turn is part of the change that started the easing,
            // so the knob eases from where it showed before rather than jumping by the correction first.
            if starting { valueOffset = valueBefore - newValue }
            value = newValue
            show()
        }
    }

    override var knobProportion: CGFloat {
        get { super.knobProportion }
        set {
            let shown = super.knobProportion
            let changed = proportion > 0 && abs(newValue - proportion) > 0.0001
            proportion = newValue
            if changed, eases {
                valueOffset = valueBefore - value
                proportionOffset = shown - newValue
                started = CACurrentMediaTime()
                if !starting {
                    starting = true
                    RunLoop.main.perform(inModes: [.common]) { [weak self] in
                        MainActor.assumeIsolated { self?.starting = false }
                    }
                }
                if link == nil {
                    let link = displayLink(target: self, selector: #selector(step))
                    link.add(to: .main, forMode: .common)
                    self.link = link
                }
            } else if changed {
                // An easing under way stops too, rather than carrying its offset onto the new geometry.
                stop()
            }
            show()
        }
    }

    // Off every screen or hidden, the display link never fires and the knob would wait mid-way.
    private var eases: Bool {
        guard !tracking, !isHiddenOrHasHiddenAncestor, let window, window.screen != nil, !window.inLiveResize else { return false }
        return !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private var remaining: Double {
        guard link != nil else { return 0 }
        let progress = (CACurrentMediaTime() - started) / Self.duration
        return progress >= 1 ? 0 : pow(1 - progress, 3)
    }

    private func show() {
        let remaining = remaining
        super.doubleValue = min(1, max(0, value + valueOffset * remaining))
        super.knobProportion = min(1, max(0, proportion + proportionOffset * CGFloat(remaining)))
    }

    @objc private func step(_ link: CADisplayLink) {
        if remaining == 0 { settle() } else { show() }
    }

    private func settle() {
        stop()
        show()
    }

    private func stop() {
        link?.invalidate()
        link = nil
        starting = false
        valueOffset = 0
        proportionOffset = 0
    }

    // A press is tested against the knob as it shows, so a press on an easing knob drags it. The drag moves the content
    // to where the scroller says, so the knob settles as the drag starts.
    override func mouseDown(with event: NSEvent) {
        whileTracking { super.mouseDown(with: event) }
    }

    override func trackKnob(with event: NSEvent) {
        settle()
        whileTracking { super.trackKnob(with: event) }
    }

    private func whileTracking(_ track: () -> Void) {
        let was = tracking
        tracking = true
        defer { tracking = was }
        track()
    }

    // Round ends: the slot stops mid-window, below the toolbar and above the composer, where square ends look cut off.
    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        let radius = slotRect.width / 2
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: slotRect, xRadius: radius, yRadius: radius).addClip()
        super.drawKnobSlot(in: slotRect, highlight: flag)
        NSGraphicsContext.restoreGraphicsState()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { settle() }
    }

    // Hidden once everything fits, it has nothing to ease, and its display link may not fire again until it shows.
    override func viewDidHide() {
        super.viewDidHide()
        settle()
    }
}

final class MacTimelineClipView: NSClipView {
    override class var isCompatibleWithResponsiveScrolling: Bool { true }
}

final class MacTimelineRootView: NSView {
    var endedLiveResize: () -> Void = {}

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        endedLiveResize()
    }
}
