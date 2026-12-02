import AppKit
import SwiftUI

// Crop and turn with the shared overlay, or draw freehand on the cropped picture. Strokes are kept in the upright
// display image's pixels, so they stay on the same part of the picture through any later crop or turn.
struct MacPhotoEditor: View {
    enum Tool: Hashable { case crop, draw }

    let state: PhotoEditState
    let isEdited: Bool
    let onDone: (MediaEdit?) -> Void
    let onRevert: () -> Void
    let onCancel: () -> Void
    @State private var tool = Tool.crop
    @State private var strokes: [InkStroke]
    @State private var color = InkColor.red
    @State private var width = InkWidth.medium
    @State private var cropped: CGImage?

    init(state: PhotoEditState, strokes: ImageEdit.Strokes?, isEdited: Bool, onDone: @escaping (MediaEdit?) -> Void,
         onRevert: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.state = state
        self.isEdited = isEdited
        self.onDone = onDone
        self.onRevert = onRevert
        self.onCancel = onCancel
        _strokes = State(initialValue: InkStroke.decode(strokes, size: state.size))
    }

    var body: some View {
        VStack(spacing: 14) {
            toolbar
            GeometryReader { proxy in stage(in: proxy.size) }
                .background(Color.black, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            HStack {
                if isEdited { Button("Revert", action: onRevert).accessibilityIdentifier("editorRevert") }
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Done", action: finish).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .onAppear { if !strokes.isEmpty { state.drawingPreview = InkStroke.render(strokes, transform: .identity, size: state.size) } }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Picker("Tool", selection: Binding(get: { tool }, set: choose)) {
                Label("Crop", systemImage: "crop.rotate").tag(Tool.crop)
                Label("Draw", systemImage: "pencil.tip").tag(Tool.draw)
            }
            .pickerStyle(.segmented)
            .fixedSize()
            Divider().frame(height: 20)
            if tool == .crop {
                Button("Rotate", systemImage: "rotate.right") { state.rotate() }
                Button("Reset", systemImage: "arrow.counterclockwise") { state.reset() }.disabled(state.isFullFrame)
            } else {
                ForEach(InkColor.allCases) { ink in
                    Button { color = ink } label: {
                        Circle().fill(Color(cgColor: ink.cgColor)).frame(width: 16, height: 16)
                            .overlay { Circle().strokeBorder(color == ink ? Color.accentColor : .secondary.opacity(0.5), lineWidth: color == ink ? 2.5 : 1) }
                            .frame(width: 24, height: 24).contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(ink.name)
                    .accessibilityLabel(ink.name)
                    .accessibilityAddTraits(color == ink ? .isSelected : [])
                }
                Picker("Width", selection: $width) {
                    ForEach(InkWidth.allCases) { Text($0.name).tag($0) }
                }
                .fixedSize()
            }
            Spacer()
            Button("Undo", systemImage: "arrow.uturn.backward", action: undo)
                .labelStyle(.iconOnly)
                .keyboardShortcut("z", modifiers: .command)
                .disabled(tool == .crop ? !state.canUndo : strokes.isEmpty)
                .help("Undo")
        }
    }

    @ViewBuilder private func stage(in size: CGSize) -> some View {
        let box = CGSize(width: max(1, size.width - 32), height: max(1, size.height - 32))
        switch tool {
        case .crop:
            if let turned = state.turned {
                let fitted = Self.fit(state.turnedSize, in: box)
                Image(decorative: turned, scale: 1).resizable()
                    .frame(width: fitted.width, height: fitted.height)
                    .overlay { CropOverlay(crop: state.crop) { state.setCrop($0, from: $1) } }
                    .frame(width: size.width, height: size.height)
            }
        case .draw:
            if let cropped {
                let fitted = Self.fit(CGSize(width: cropped.width, height: cropped.height), in: box)
                Image(decorative: cropped, scale: 1).resizable()
                    .frame(width: fitted.width, height: fitted.height)
                    .overlay {
                        InkCanvas(strokes: $strokes, color: color, width: width,
                                  toCanvas: state.current.uprightToCrop(upright: state.size, canvas: fitted))
                    }
                    .clipped()
                    .frame(width: size.width, height: size.height)
            }
        }
    }

    private func choose(_ next: Tool) {
        guard next != tool else { return }
        if next == .draw { cropped = state.cropped } else { state.drawingPreview = InkStroke.render(strokes, transform: .identity, size: state.size) }
        tool = next
    }

    private func undo() {
        if tool == .crop { state.undo() } else if !strokes.isEmpty { strokes.removeLast() }
    }

    private func finish() {
        let size = state.overlaySize
        let overlay = strokes.isEmpty ? nil : InkStroke.render(strokes, transform: state.current.uprightToCrop(upright: state.size, canvas: size), size: size)
        let edit = state.edit(drawing: overlay, strokes: InkStroke.encode(strokes, size: state.size))
        onDone(edit.isOriginal ? nil : .image(edit))
    }

    static func fit(_ content: CGSize, in box: CGSize) -> CGSize {
        guard content.width > 0, content.height > 0 else { return .zero }
        let scale = min(box.width / content.width, box.height / content.height)
        return CGSize(width: content.width * scale, height: content.height * scale)
    }
}

// Freehand strokes over the cropped picture; each point is stored in upright image pixels.
private struct InkCanvas: View {
    @Binding var strokes: [InkStroke]
    let color: InkColor
    let width: InkWidth
    // Upright image pixels to canvas points.
    let toCanvas: CGAffineTransform
    @State private var current: InkStroke?

    var body: some View {
        Canvas { context, _ in
            for stroke in strokes + (current.map { [$0] } ?? []) {
                context.stroke(Path(stroke.path(toCanvas)), with: .color(Color(cgColor: stroke.color.cgColor)),
                               style: StrokeStyle(lineWidth: stroke.width * toCanvas.scale, lineCap: .round, lineJoin: .round))
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            let point = value.location.applying(toCanvas.inverted())
            if current == nil { current = InkStroke(points: [], color: color, width: width.points / max(toCanvas.scale, 0.001)) }
            current?.points.append(point)
        }.onEnded { _ in
            if let current { strokes.append(current) }
            current = nil
        })
        .accessibilityElement()
        .accessibilityLabel("Drawing on the photo")
        .accessibilityValue(strokes.isEmpty ? "No strokes" : "\(strokes.count) \(strokes.count == 1 ? "stroke" : "strokes")")
    }
}

enum InkWidth: CGFloat, CaseIterable, Identifiable {
    case thin = 3, medium = 7, thick = 14

    var id: CGFloat { rawValue }
    var points: CGFloat { rawValue }
    var name: String {
        switch self {
        case .thin: "Thin"
        case .medium: "Medium"
        case .thick: "Thick"
        }
    }
}

enum InkColor: String, Codable, CaseIterable, Identifiable {
    case red, yellow, green, blue, white, black

    var id: String { rawValue }
    var name: String { rawValue.capitalized }
    var cgColor: CGColor {
        switch self {
        case .red: CGColor(srgbRed: 1, green: 0.23, blue: 0.19, alpha: 1)
        case .yellow: CGColor(srgbRed: 1, green: 0.8, blue: 0, alpha: 1)
        case .green: CGColor(srgbRed: 0.2, green: 0.78, blue: 0.35, alpha: 1)
        case .blue: CGColor(srgbRed: 0, green: 0.48, blue: 1, alpha: 1)
        case .white: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        case .black: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        }
    }
}

struct InkStroke: Codable, Equatable {
    var points: [CGPoint]
    let color: InkColor
    // In upright image pixels.
    let width: CGFloat

    func path(_ transform: CGAffineTransform) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first.applying(transform))
        // A tap leaves a dot.
        if points.count == 1 { path.addLine(to: first.applying(transform)) }
        for point in points.dropFirst() { path.addLine(to: point.applying(transform)) }
        return path
    }

    // `transform` maps upright image pixels into an image of `size` pixels, origin at the top left.
    static func render(_ strokes: [InkStroke], transform: CGAffineTransform, size: CGSize) -> CGImage? {
        guard !strokes.isEmpty, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for stroke in strokes {
            context.addPath(stroke.path(transform))
            context.setStrokeColor(stroke.color.cgColor)
            context.setLineWidth(stroke.width * transform.scale)
            context.strokePath()
        }
        return context.makeImage()
    }

    static func encode(_ strokes: [InkStroke], size: CGSize) -> ImageEdit.Strokes? {
        guard !strokes.isEmpty, let data = try? JSONEncoder().encode(strokes) else { return nil }
        return ImageEdit.Strokes(data: data, space: size)
    }

    static func decode(_ strokes: ImageEdit.Strokes?, size: CGSize) -> [InkStroke] {
        guard let strokes, let decoded = try? JSONDecoder().decode([InkStroke].self, from: strokes.data) else { return [] }
        guard strokes.space != size, strokes.space.width > 0, strokes.space.height > 0 else { return decoded }
        let scale = CGAffineTransform(scaleX: size.width / strokes.space.width, y: size.height / strokes.space.height)
        return decoded.map { InkStroke(points: $0.points.map { $0.applying(scale) }, color: $0.color, width: $0.width * scale.scale) }
    }
}

private extension CGAffineTransform {
    // How much the transform enlarges a length, for line widths.
    var scale: CGFloat { sqrt(abs(a * d - b * c)) }
}
