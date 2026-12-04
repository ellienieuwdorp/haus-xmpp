import PencilKit
import SwiftUI

// Draws with PencilKit on the cropped picture. Strokes are kept in the upright display image's pixels, so they stay on
// the same part of the picture through any later crop or turn.
struct PhotoDrawTool: View {
    let state: PhotoEditState
    let onDone: (ImageEdit.Strokes?) -> Void
    let onCancel: () -> Void
    @State private var drawing: PKDrawing
    @State private var picture: CGImage?
    @State private var pickerInset: CGFloat = 0
    @State private var undo = UndoManager()
    @State private var canUndo = false

    init(state: PhotoEditState, strokes: ImageEdit.Strokes?, onDone: @escaping (ImageEdit.Strokes?) -> Void, onCancel: @escaping () -> Void) {
        self.state = state
        self.onDone = onDone
        self.onCancel = onCancel
        _drawing = State(initialValue: PhotoInk.drawing(from: strokes, size: state.size))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: onCancel) { Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)) }
                    .buttonStyle(CircularGlassButtonStyle(diameter: 44, tinted: false))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Cancel drawing").accessibilityIdentifier("editorCancel")
                Spacer()
                Button { undo.undo() } label: { Image(systemName: "arrow.uturn.backward").font(.system(size: 17, weight: .semibold)) }
                    .buttonStyle(CircularGlassButtonStyle(diameter: 44, tinted: false))
                    .keyboardShortcut("z")
                    .disabled(!canUndo)
                    .accessibilityLabel("Undo").accessibilityIdentifier("editorUndo")
                Button { onDone(PhotoInk.strokes(drawing, size: state.size)) } label: {
                    Image(systemName: "checkmark").font(.system(size: 17, weight: .bold))
                }
                .buttonStyle(CircularGlassButtonStyle(diameter: 44))
                .keyboardShortcut(.defaultAction)
                .accessibilityLabel("Done").accessibilityIdentifier("editorDone")
            }
            .padding(.horizontal, 16).padding(.top, 8)
            GeometryReader { proxy in canvas(in: proxy.size) }
                .padding(.horizontal, 16).padding(.vertical, 20)
            Color.clear.frame(height: pickerInset)
        }
        .onAppear { picture = state.cropped }
        // A stroke reaches the undo history only after the canvas has reported it.
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerCheckpoint, object: undo)) { _ in
            let next = undo.canUndo
            if canUndo != next { canUndo = next }
        }
    }

    @ViewBuilder private func canvas(in size: CGSize) -> some View {
        if let picture {
            let fitted = Self.fit(CGSize(width: picture.width, height: picture.height), in: size)
            Image(decorative: picture, scale: 1).resizable()
                .frame(width: fitted.width, height: fitted.height)
                .overlay {
                    DrawingCanvas(drawing: $drawing, toImage: state.current.uprightToCrop(upright: state.size, canvas: fitted).inverted(),
                                  pickerInset: $pickerInset, undo: undo)
                }
                .clipped()
                .frame(width: size.width, height: size.height)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Drawing on the photo")
        }
    }

    private static func fit(_ content: CGSize, in box: CGSize) -> CGSize {
        guard content.width > 0, content.height > 0 else { return .zero }
        let scale = min(box.width / content.width, box.height / content.height)
        return CGSize(width: content.width * scale, height: content.height * scale)
    }
}

enum PhotoInk {
    static func drawing(from strokes: ImageEdit.Strokes?, size: CGSize) -> PKDrawing {
        guard let strokes, let drawing = try? PKDrawing(data: strokes.data) else { return PKDrawing() }
        guard strokes.space != size, strokes.space.width > 0, strokes.space.height > 0 else { return drawing }
        return drawing.transformed(using: CGAffineTransform(scaleX: size.width / strokes.space.width, y: size.height / strokes.space.height))
    }

    static func strokes(_ drawing: PKDrawing, size: CGSize) -> ImageEdit.Strokes? {
        drawing.strokes.isEmpty ? nil : ImageEdit.Strokes(data: drawing.dataRepresentation(), space: size)
    }

    // The strokes over the upright picture, for the crop stage.
    @MainActor static func upright(_ strokes: ImageEdit.Strokes?, state: PhotoEditState) -> CGImage? {
        strokes.flatMap { render(drawing(from: $0, size: state.size), size: state.size) }
    }

    // The strokes over exactly the crop, at the size that is sent.
    @MainActor static func overlay(_ strokes: ImageEdit.Strokes?, state: PhotoEditState) -> CGImage? {
        guard let strokes else { return nil }
        let size = state.overlaySize
        return render(drawing(from: strokes, size: state.size).transformed(using: state.current.uprightToCrop(upright: state.size, canvas: size)), size: size)
    }

    // Ink keeps the colours it was picked in: PencilKit would otherwise invert dark and light ink in dark mode.
    @MainActor private static func render(_ drawing: PKDrawing, size: CGSize) -> CGImage? {
        var image: CGImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = drawing.image(from: CGRect(origin: .zero, size: size), scale: 1).cgImage
        }
        return image
    }
}
