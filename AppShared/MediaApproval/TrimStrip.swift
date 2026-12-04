import AVFoundation
import SwiftUI
import UIKit

struct TrimStrip: UIViewRepresentable {
    let session: VideoEditSession
    let player: TrimPlayer
    let onTrim: () -> Void
    let onDrag: (Bool) -> Void

    func makeUIView(context: Context) -> TrimStripView {
        let view = TrimStripView(session: session, player: player, onTrim: onTrim)
        view.onDrag = onDrag
        return view
    }

    func updateUIView(_ view: TrimStripView, context: Context) { view.show(session.trim) }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TrimStripView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 300, height: TrimStripView.height)
    }
}

// Where a strip of `width` points puts a clip's times, with room for a handle at each end.
struct TrimStripGeometry: Equatable {
    static let handle: CGFloat = 16
    let width: CGFloat
    let duration: Double

    var track: CGFloat { max(width - 2 * Self.handle, 1) }
    func x(_ seconds: Double) -> CGFloat { Self.handle + CGFloat(seconds / max(duration, 0.001)) * track }
    func seconds(_ x: CGFloat) -> Double { min(max(0, Double((x - Self.handle) / track) * duration), duration) }

    // The end whose handle is nearest, if the touch is close enough to mean one. The handles sit outside the selection.
    func end(at x: CGFloat, trim: VideoTrim, reach: CGFloat) -> VideoTrim.End? {
        let start = abs(x - (self.x(trim.start) - Self.handle / 2)), end = abs(x - (self.x(trim.end) + Self.handle / 2))
        guard min(start, end) <= Self.handle / 2 + reach else { return nil }
        return start < end ? .start : .end
    }
}

// A strip of the clip's frames with a handle at each end of the selection. A touch takes the nearest handle, or moves the
// playhead. Positions are in the strip itself, which stays still, and count from where the touch began. Moves set layer
// frames only; the session learns the selection when the touch ends.
final class TrimStripView: UIView {
    static let height: CGFloat = 44
    private static let reach: CGFloat = 14
    private static let line: CGFloat = 3
    private static let frameCount = 12

    private enum Drag {
        case end(VideoTrim.End, from: CGFloat, base: VideoTrim)
        case playhead
    }

    private let session: VideoEditSession
    private let player: TrimPlayer
    private let onTrim: () -> Void
    var onDrag: (Bool) -> Void = { _ in }
    private var trim: VideoTrim
    private var drag: Drag? { didSet { if (drag == nil) != (oldValue == nil) { onDrag(drag != nil) } } }
    private var playhead: Double
    private let track = UIView()
    private var frameViews: [UIImageView] = []
    private let shades = [UIView(), UIView()]
    private let edges = [UIView(), UIView()]
    private let handles = [TrimHandle(systemName: "chevron.compact.left"), TrimHandle(systemName: "chevron.compact.right")]
    private let cursor = UIView()
    private let bubble = UILabel()
    private let haptics = UIImpactFeedbackGenerator(style: .light)
    private var limited = false
    private var loading: Task<Void, Never>?

    private var geometry: TrimStripGeometry { TrimStripGeometry(width: bounds.width, duration: session.duration) }
    private var isTrimmed: Bool { VideoTrimEstimate.edit(trim, duration: session.duration) != nil }

    init(session: VideoEditSession, player: TrimPlayer, onTrim: @escaping () -> Void) {
        self.session = session
        self.player = player
        self.onTrim = onTrim
        trim = session.trim
        playhead = session.trim.start
        super.init(frame: .zero)
        isMultipleTouchEnabled = false
        track.backgroundColor = UIColor(white: 0.2, alpha: 1)
        track.layer.cornerRadius = 8
        track.clipsToBounds = true
        frameViews = (0..<Self.frameCount).map { _ in
            let view = UIImageView()
            view.contentMode = .scaleAspectFill
            view.clipsToBounds = true
            track.addSubview(view)
            return view
        }
        shades.forEach { $0.backgroundColor = UIColor.black.withAlphaComponent(0.6); track.addSubview($0) }
        cursor.backgroundColor = .white
        cursor.layer.cornerRadius = 1.5
        bubble.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        bubble.textColor = .white
        bubble.textAlignment = .center
        bubble.backgroundColor = UIColor.black.withAlphaComponent(0.7)
        bubble.layer.cornerRadius = 11
        bubble.clipsToBounds = true
        bubble.alpha = 0
        for view in [track] + edges + handles + [cursor, bubble] as [UIView] {
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        player.onTime = { [weak self] seconds in self?.played(to: seconds) }
        prepareAccessibility()
        loading = Task { [weak self] in await self?.loadFrames() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { loading?.cancel() }

    func show(_ next: VideoTrim) {
        guard drag == nil, next != trim else { return }
        trim = next
        setNeedsLayout()
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { bounds.insetBy(dx: -Self.reach, dy: -6).contains(point) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let x = touches.first?.location(in: self).x else { return }
        haptics.prepare()
        player.pause()
        if let end = geometry.end(at: x, trim: trim, reach: Self.reach) {
            drag = .end(end, from: x, base: trim)
            player.seek(to: end == .start ? trim.start : trim.end, exact: false)
        } else {
            drag = .playhead
            scrub(to: x, exact: false)
        }
        setNeedsLayout()
        UIView.animate(withDuration: 0.15) { self.bubble.alpha = 1 }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let x = touches.first?.location(in: self).x, let drag else { return }
        switch drag {
        case .playhead: scrub(to: x, exact: false)
        case .end(let end, let from, let base):
            let delta = Double((x - from) / geometry.track) * session.duration
            trim = session.moved(end, by: delta, from: base)
            let edge = end == .start ? trim.start : trim.end
            limit(abs(edge - (end == .start ? base.start : base.end) - delta) > 0.001)
            player.seek(to: edge, exact: false)
        }
        setNeedsLayout()
        layoutIfNeeded()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finish() }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finish() }

    private func finish() {
        guard let drag else { return }
        self.drag = nil
        limited = false
        switch drag {
        case .playhead: player.seek(to: playhead, exact: true)
        case .end(let end, _, let base):
            let edge = end == .start ? trim.start : trim.end
            playhead = edge
            session.setTrim(trim, from: base)
            player.loop(trim)
            player.seek(to: edge, exact: true)
            if trim != base { onTrim() }
        }
        setNeedsLayout()
        UIView.animate(withDuration: 0.2) { self.bubble.alpha = 0 }
    }

    private func scrub(to x: CGFloat, exact: Bool) {
        playhead = min(max(trim.start, geometry.seconds(x)), trim.end)
        player.seek(to: playhead, exact: exact)
    }

    private func limit(_ now: Bool) {
        if now, !limited { haptics.impactOccurred() }
        limited = now
    }

    private func played(to seconds: Double) {
        guard drag == nil else { return }
        playhead = min(max(trim.start, seconds), trim.end)
        layoutCursor()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let geometry = geometry, handle = TrimStripGeometry.handle, height = bounds.height
        track.frame = CGRect(x: handle, y: 0, width: geometry.track, height: height)
        // Square where a handle covers the corner.
        var corners: CACornerMask = []
        if trim.start > 0 { corners.formUnion([.layerMinXMinYCorner, .layerMinXMaxYCorner]) }
        if trim.end < session.duration { corners.formUnion([.layerMaxXMinYCorner, .layerMaxXMaxYCorner]) }
        track.layer.maskedCorners = corners
        let slice = geometry.track / CGFloat(Self.frameCount)
        for (index, view) in frameViews.enumerated() { view.frame = CGRect(x: CGFloat(index) * slice, y: 0, width: slice + 0.5, height: height) }
        let start = geometry.x(trim.start), end = geometry.x(trim.end)
        shades[0].frame = CGRect(x: 0, y: 0, width: start - handle, height: height)
        shades[1].frame = CGRect(x: end - handle, y: 0, width: max(0, geometry.track + handle - end), height: height)
        handles[0].frame = CGRect(x: start - handle, y: 0, width: handle, height: height)
        handles[1].frame = CGRect(x: end, y: 0, width: handle, height: height)
        edges[0].frame = CGRect(x: start, y: 0, width: end - start, height: Self.line)
        edges[1].frame = CGRect(x: start, y: height - Self.line, width: end - start, height: Self.line)
        let trimming = if case .end = drag { true } else { false }
        // Yellow says that part of the clip is left out.
        let color = isTrimmed || trimming ? UIColor.systemYellow : UIColor.white
        for view in edges { view.backgroundColor = color }
        for view in handles { view.backgroundColor = color }
        handles[0].layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        handles[1].layer.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        cursor.isHidden = trimming
        layoutCursor()
        layoutBubble()
    }

    private func layoutCursor() {
        cursor.frame = CGRect(x: geometry.x(playhead) - 1.5, y: -3, width: 3, height: bounds.height + 6)
    }

    private func layoutBubble() {
        let seconds: Double, x: CGFloat
        switch drag {
        case .end(.start, _, _): (seconds, x) = (trim.start, geometry.x(trim.start))
        case .end(.end, _, _): (seconds, x) = (trim.end, geometry.x(trim.end))
        case .playhead: (seconds, x) = (playhead, geometry.x(playhead))
        case nil: return
        }
        bubble.text = Self.label(seconds)
        let width = bubble.intrinsicContentSize.width + 16
        bubble.frame = CGRect(x: min(max(0, x - width / 2), bounds.width - width), y: -30, width: width, height: 22)
    }

    // Tenths, since a handle moves by less than a second.
    private static func label(_ seconds: Double) -> String {
        let tenths = Int((seconds * 10).rounded())
        return String(format: "%d:%02d.%d", tenths / 600, tenths / 10 % 60, tenths % 10)
    }

    // Evenly spaced frames, small enough to keep a long clip's strip cheap.
    private func loadFrames() async {
        let generator = AVAssetImageGenerator(asset: session.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 160)
        let duration = session.duration, count = Double(Self.frameCount)
        let times = (0..<Self.frameCount).map { CMTime(seconds: duration * (Double($0) + 0.5) / count, preferredTimescale: 600) }
        var index = 0
        for await result in generator.images(for: times) {
            guard !Task.isCancelled, index < frameViews.count else { return }
            if let image = try? result.image { frameViews[index].image = UIImage(cgImage: image) }
            index += 1
        }
    }

    private func prepareAccessibility() {
        let start = TrimHandleElement(strip: self, end: .start), end = TrimHandleElement(strip: self, end: .end)
        accessibilityElements = [start, end]
        accessibilityIdentifier = "trimStrip"
    }

    fileprivate func accessibilityFrame(of end: VideoTrim.End) -> CGRect {
        let centre = end == .start ? geometry.x(trim.start) - TrimStripGeometry.handle / 2 : geometry.x(trim.end) + TrimStripGeometry.handle / 2
        return UIAccessibility.convertToScreenCoordinates(CGRect(x: centre - 22, y: 0, width: 44, height: bounds.height), in: self)
    }

    fileprivate func accessibilityValue(of end: VideoTrim.End) -> String {
        MediaDuration.spokenLabel(end == .start ? trim.start : trim.end)
    }

    fileprivate func step(_ end: VideoTrim.End, by seconds: Double) {
        let base = session.trim
        trim = session.moved(end, by: seconds, from: base)
        guard trim != base else { return }
        session.setTrim(trim, from: base)
        player.loop(trim)
        player.seek(to: end == .start ? trim.start : trim.end, exact: true)
        onTrim()
        setNeedsLayout()
    }
}

private final class TrimHandle: UIView {
    private let icon: UIImageView

    init(systemName: String) {
        icon = UIImageView(image: UIImage(systemName: systemName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .bold)))
        super.init(frame: .zero)
        icon.tintColor = .black
        icon.contentMode = .center
        layer.cornerRadius = 8
        addSubview(icon)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        icon.frame = bounds
    }
}

private final class TrimHandleElement: UIAccessibilityElement {
    private weak var strip: TrimStripView?
    private let end: VideoTrim.End

    init(strip: TrimStripView, end: VideoTrim.End) {
        self.strip = strip
        self.end = end
        super.init(accessibilityContainer: strip)
        accessibilityLabel = end == .start ? "Start of selection" : "End of selection"
        accessibilityIdentifier = end == .start ? "trimStart" : "trimEnd"
        accessibilityTraits = .adjustable
    }

    override var accessibilityFrame: CGRect {
        get { strip?.accessibilityFrame(of: end) ?? .zero }
        set {}
    }

    override var accessibilityValue: String? {
        get { strip?.accessibilityValue(of: end) }
        set {}
    }

    override func accessibilityIncrement() { strip?.step(end, by: 0.5) }
    override func accessibilityDecrement() { strip?.step(end, by: -0.5) }
}
