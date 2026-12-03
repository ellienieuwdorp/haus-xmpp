import SwiftUI

// Which part of the crop a drag moves.
enum CropHandle: CaseIterable, Hashable {
    case topLeading, top, topTrailing, trailing, bottomTrailing, bottom, bottomLeading, leading, body

    var movesLeft: Bool { [.topLeading, .leading, .bottomLeading].contains(self) }
    var movesRight: Bool { [.topTrailing, .trailing, .bottomTrailing].contains(self) }
    var movesTop: Bool { [.topLeading, .top, .topTrailing].contains(self) }
    var movesBottom: Bool { [.bottomLeading, .bottom, .bottomTrailing].contains(self) }
    var isCorner: Bool { [.topLeading, .topTrailing, .bottomTrailing, .bottomLeading].contains(self) }

    // `delta` and `minimum` are shares of the image. Edges stop at the image and at the minimum size; the body moves
    // the whole crop and stops at the image's edges.
    func adjust(_ rect: CGRect, by delta: CGSize, minimum: CGSize) -> CGRect {
        if self == .body {
            let x = min(max(0, rect.minX + delta.width), 1 - rect.width), y = min(max(0, rect.minY + delta.height), 1 - rect.height)
            return CGRect(x: x, y: y, width: rect.width, height: rect.height)
        }
        var (minX, minY, maxX, maxY) = (rect.minX, rect.minY, rect.maxX, rect.maxY)
        if movesLeft { minX = min(max(0, minX + delta.width), maxX - minimum.width) }
        if movesRight { maxX = max(min(1, maxX + delta.width), minX + minimum.width) }
        if movesTop { minY = min(max(0, minY + delta.height), maxY - minimum.height) }
        if movesBottom { maxY = max(min(1, maxY + delta.height), minY + minimum.height) }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    func point(in rect: CGRect) -> CGPoint {
        CGPoint(x: movesLeft ? rect.minX : movesRight ? rect.maxX : rect.midX, y: movesTop ? rect.minY : movesBottom ? rect.maxY : rect.midY)
    }
}

// Laid exactly over the image it crops: the image outside the crop is dimmed, and corner and edge handles resize it.
// The crop is normalised with its origin at the top left.
struct CropOverlay: View {
    let crop: CGRect
    let onChange: (_ crop: CGRect, _ before: CGRect?) -> Void
    @State private var dragStart: (handle: CropHandle, rect: CGRect)?

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let frame = CGRect(x: crop.minX * size.width, y: crop.minY * size.height, width: crop.width * size.width, height: crop.height * size.height)
            ZStack(alignment: .topLeading) {
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: size))
                    path.addRect(frame)
                }
                .fill(Color.black.opacity(0.6), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)
                grid(frame, visible: dragStart != nil)
                Rectangle().strokeBorder(.white, lineWidth: 1.5)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                    .allowsHitTesting(false)
                Color.clear
                    .frame(width: frame.width, height: frame.height)
                    .contentShape(Rectangle())
                    .gesture(drag(.body, size: size))
                    .position(x: frame.midX, y: frame.midY)
                ForEach(CropHandle.allCases.filter { $0 != .body }, id: \.self) { handle in
                    HandleMark(handle: handle)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        .gesture(drag(handle, size: size))
                        .position(handle.point(in: frame))
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Crop")
            .accessibilityValue("\(Int((crop.width * 100).rounded())) percent wide, \(Int((crop.height * 100).rounded())) percent high")
            .accessibilityAction(named: "Make crop smaller") { step(-0.05) }
            .accessibilityAction(named: "Make crop larger") { step(0.05) }
            .accessibilityIdentifier("cropArea")
        }
    }

    private func drag(_ handle: CropHandle, size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let start = dragStart?.rect ?? crop
                if dragStart == nil { dragStart = (handle, crop) }
                let delta = CGSize(width: value.translation.width / max(size.width, 1), height: value.translation.height / max(size.height, 1))
                onChange(handle.adjust(start, by: delta, minimum: minimum(in: size)), nil)
            }
            .onEnded { _ in
                let before = dragStart?.rect
                dragStart = nil
                onChange(crop, before)
            }
    }

    // A crop never gets smaller than a finger can grab, nor below the model's own minimum.
    private func minimum(in size: CGSize) -> CGSize {
        CGSize(width: max(ImageEdit.smallestCrop, 60 / max(size.width, 1)), height: max(ImageEdit.smallestCrop, 60 / max(size.height, 1)))
    }

    private func step(_ amount: CGFloat) {
        let grown = crop.insetBy(dx: -amount * crop.width / 2, dy: -amount * crop.height / 2).intersection(ImageEdit.fullFrame)
        guard grown.width >= ImageEdit.smallestCrop, grown.height >= ImageEdit.smallestCrop else { return }
        onChange(grown, crop)
    }

    @ViewBuilder private func grid(_ frame: CGRect, visible: Bool) -> some View {
        if visible {
            Path { path in
                for third in [1.0 / 3, 2.0 / 3] {
                    path.move(to: CGPoint(x: frame.minX + frame.width * third, y: frame.minY))
                    path.addLine(to: CGPoint(x: frame.minX + frame.width * third, y: frame.maxY))
                    path.move(to: CGPoint(x: frame.minX, y: frame.minY + frame.height * third))
                    path.addLine(to: CGPoint(x: frame.maxX, y: frame.minY + frame.height * third))
                }
            }
            .stroke(.white.opacity(0.6), lineWidth: 0.5)
            .allowsHitTesting(false)
        }
    }
}

// A thick L at a corner, a short bar on an edge, drawn inside the crop's border.
private struct HandleMark: View {
    let handle: CropHandle

    var body: some View {
        Canvas { context, size in
            let centre = CGPoint(x: size.width / 2, y: size.height / 2)
            let arm: CGFloat = handle.isCorner ? 18 : 12
            var path = Path()
            let dx: CGFloat = handle.movesLeft ? 1 : -1, dy: CGFloat = handle.movesTop ? 1 : -1
            if handle.isCorner {
                path.move(to: CGPoint(x: centre.x + dx * arm, y: centre.y))
                path.addLine(to: centre)
                path.addLine(to: CGPoint(x: centre.x, y: centre.y + dy * arm))
            } else if handle.movesTop || handle.movesBottom {
                path.move(to: CGPoint(x: centre.x - arm, y: centre.y))
                path.addLine(to: CGPoint(x: centre.x + arm, y: centre.y))
            } else {
                path.move(to: CGPoint(x: centre.x, y: centre.y - arm))
                path.addLine(to: CGPoint(x: centre.x, y: centre.y + arm))
            }
            context.stroke(path, with: .color(.white), style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
        }
    }
}
