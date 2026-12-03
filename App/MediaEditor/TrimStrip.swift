import SwiftUI

// The clip's frames in a row, the selection framed between two handles and the rest dimmed. VoiceOver adjusts each
// handle in half-second steps.
struct TrimStrip: View {
    let session: VideoEditSession
    let frames: [CGImage]
    let playhead: Double
    let onScrub: (Double) -> Void
    let onCommit: () -> Void
    @State private var dragStart: VideoTrim?

    private static let handleWidth: CGFloat = 18
    private static let height: CGFloat = 56
    private static let step = 0.5

    var body: some View {
        GeometryReader { proxy in
            let track = max(1, proxy.size.width - 2 * Self.handleWidth)
            let x = { (seconds: Double) in Self.handleWidth + CGFloat(seconds / max(session.duration, 0.001)) * track }
            let start = x(session.trim.start), end = x(session.trim.end)
            ZStack(alignment: .topLeading) {
                filmstrip.frame(width: track, height: Self.height).offset(x: Self.handleWidth)
                Color.black.opacity(0.6).frame(width: max(0, start - Self.handleWidth), height: Self.height).offset(x: Self.handleWidth)
                Color.black.opacity(0.6).frame(width: max(0, Self.handleWidth + track - end), height: Self.height).offset(x: end)
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.yellow, lineWidth: 3)
                    .frame(width: end - start + 2 * Self.handleWidth, height: Self.height)
                    .offset(x: start - Self.handleWidth)
                    .allowsHitTesting(false)
                if playhead > session.trim.start, playhead < session.trim.end {
                    Capsule().fill(.white).frame(width: 3, height: Self.height + 8).offset(x: x(playhead) - 1.5, y: -4)
                        .allowsHitTesting(false)
                }
                handle(.start, track: track).offset(x: start - Self.handleWidth)
                handle(.end, track: track).offset(x: end)
            }
        }
        .frame(height: Self.height)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Trim")
    }

    private var filmstrip: some View {
        HStack(spacing: 0) {
            ForEach(Array(frames.enumerated()), id: \.offset) { _, frame in
                Color.clear.overlay { Image(decorative: frame, scale: 1).resizable().scaledToFill() }.clipped()
            }
        }
        .background(Color.white.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .accessibilityHidden(true)
    }

    private func handle(_ end: VideoTrim.End, track: CGFloat) -> some View {
        let seconds = end == .start ? session.trim.start : session.trim.end
        return RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.yellow)
            .overlay {
                Image(systemName: end == .start ? "chevron.compact.left" : "chevron.compact.right")
                    .font(.system(size: 16, weight: .bold)).foregroundStyle(.black)
            }
            .frame(width: Self.handleWidth, height: Self.height)
            // Wider to the outside than it looks, so a finger finds it.
            .frame(width: 44, height: Self.height, alignment: end == .start ? .trailing : .leading)
            .offset(x: end == .start ? -(44 - Self.handleWidth) : 0)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let base = dragStart ?? session.trim
                if dragStart == nil { dragStart = session.trim }
                let delta = Double(value.translation.width / track) * session.duration
                let next = session.moved(end, by: delta, from: base)
                session.setTrim(next)
                onScrub(end == .start ? next.start : next.end)
            }.onEnded { _ in
                session.setTrim(session.trim, from: dragStart)
                dragStart = nil
                onCommit()
            })
            .accessibilityElement()
            .accessibilityLabel(end == .start ? "Start of selection" : "End of selection")
            .accessibilityValue(Self.spoken(seconds))
            .accessibilityAdjustableAction { direction in
                let delta = direction == .increment ? Self.step : direction == .decrement ? -Self.step : 0
                guard delta != 0 else { return }
                let before = session.trim
                session.setTrim(session.moved(end, by: delta, from: before), from: before)
                onScrub(end == .start ? session.trim.start : session.trim.end)
                onCommit()
            }
            .accessibilityIdentifier(end == .start ? "trimStart" : "trimEnd")
    }

    // "4.5 seconds", "1 minute 2.5 seconds": the half seconds a step moves are heard.
    static func spoken(_ seconds: Double) -> String {
        let tenths = (seconds * 10).rounded() / 10
        let minutes = Int(tenths) / 60, rest = tenths - Double(minutes * 60)
        let part = rest.formatted(.number.precision(.fractionLength(0...1))) + (rest == 1 ? " second" : " seconds")
        return minutes == 0 ? part : "\(minutes) \(minutes == 1 ? "minute" : "minutes") \(part)"
    }
}
