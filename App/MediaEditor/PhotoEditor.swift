import PencilKit
import SwiftUI

// Crop and turn, or draw with PencilKit on the cropped picture. Strokes are kept in the upright display image's
// pixels, so they stay on the same part of the picture through any later crop or turn.
struct PhotoEditor: View {
    enum Tool { case crop, draw }

    let state: PhotoEditState
    let actions: EditorActions
    @State private var tool = Tool.crop
    @State private var drawing: PKDrawing
    @State private var drawingImage: CGImage?
    @State private var pickerInset: CGFloat = 0

    init(state: PhotoEditState, strokes: ImageEdit.Strokes?, actions: EditorActions) {
        self.state = state
        self.actions = actions
        _drawing = State(initialValue: Self.drawing(from: strokes, size: state.size))
    }

    var body: some View {
        VStack(spacing: 0) {
            EditorTopBar(actions: actions, finish: finish) {
                HStack(spacing: 8) {
                    EditorToolButton(title: "Crop and rotate", systemImage: "crop.rotate", selected: tool == .crop) { choose(.crop) }
                        .accessibilityIdentifier("editorCropTool")
                    EditorToolButton(title: "Draw", systemImage: "pencil.tip", selected: tool == .draw) { choose(.draw) }
                        .accessibilityIdentifier("editorDrawTool")
                }
            }
            GeometryReader { proxy in stage(in: proxy.size) }
                .padding(.horizontal, 16).padding(.vertical, 20)
            if tool == .crop {
                cropControls
            } else {
                Color.clear.frame(height: pickerInset)
            }
        }
        .onAppear { if !drawing.strokes.isEmpty { state.drawingPreview = uprightDrawing() } }
    }

    @ViewBuilder private func stage(in size: CGSize) -> some View {
        switch tool {
        case .crop:
            if let turned = state.turned {
                let fitted = Self.fit(state.turnedSize, in: size)
                Image(decorative: turned, scale: 1).resizable()
                    .frame(width: fitted.width, height: fitted.height)
                    .overlay { CropOverlay(crop: state.crop) { state.setCrop($0, from: $1) } }
                    .frame(width: size.width, height: size.height)
            }
        case .draw:
            if let drawingImage {
                let fitted = Self.fit(CGSize(width: drawingImage.width, height: drawingImage.height), in: size)
                Image(decorative: drawingImage, scale: 1).resizable()
                    .frame(width: fitted.width, height: fitted.height)
                    .overlay {
                        DrawingCanvas(drawing: $drawing, toImage: state.current.uprightToCrop(upright: state.size, canvas: fitted).inverted(),
                                      pickerInset: $pickerInset)
                    }
                    .clipped()
                    .frame(width: size.width, height: size.height)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Drawing on the photo")
            }
        }
    }

    private var cropControls: some View {
        HStack(spacing: 20) {
            EditorToolButton(title: "Rotate", systemImage: "rotate.right") { state.rotate() }
                .accessibilityIdentifier("editorRotate")
            EditorToolButton(title: "Reset crop", systemImage: "arrow.counterclockwise") { state.reset() }
                .disabled(state.isFullFrame)
            EditorToolButton(title: "Undo", systemImage: "arrow.uturn.backward") { state.undo() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!state.canUndo)
            if actions.isEdited {
                Button("Revert", action: actions.revert)
                    .buttonStyle(.glass)
                    .frame(minHeight: 44)
                    .accessibilityHint("Goes back to the photo as you picked it")
                    .accessibilityIdentifier("editorRevert")
            }
        }
        .padding(.bottom, 12)
    }

    private func choose(_ next: Tool) {
        guard next != tool else { return }
        if next == .draw {
            drawingImage = state.cropped
        } else {
            state.drawingPreview = drawing.strokes.isEmpty ? nil : uprightDrawing()
        }
        tool = next
    }

    private func finish() {
        let strokes = drawing.strokes.isEmpty ? nil : ImageEdit.Strokes(data: drawing.dataRepresentation(), space: state.size)
        let overlaySize = state.overlaySize
        let overlay = strokes == nil ? nil
            : Self.render(drawing.transformed(using: state.current.uprightToCrop(upright: state.size, canvas: overlaySize)), size: overlaySize)
        let edit = state.edit(drawing: overlay, strokes: strokes)
        actions.done(edit.isOriginal ? nil : .image(edit))
    }

    private func uprightDrawing() -> CGImage? { Self.render(drawing, size: state.size) }

    // Ink keeps the colours it was picked in: PencilKit would otherwise invert dark and light ink in dark mode.
    private static func render(_ drawing: PKDrawing, size: CGSize) -> CGImage? {
        var image: CGImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = drawing.image(from: CGRect(origin: .zero, size: size), scale: 1).cgImage
        }
        return image
    }

    private static func drawing(from strokes: ImageEdit.Strokes?, size: CGSize) -> PKDrawing {
        guard let strokes, let drawing = try? PKDrawing(data: strokes.data) else { return PKDrawing() }
        guard strokes.space != size, strokes.space.width > 0, strokes.space.height > 0 else { return drawing }
        return drawing.transformed(using: CGAffineTransform(scaleX: size.width / strokes.space.width, y: size.height / strokes.space.height))
    }

    static func fit(_ content: CGSize, in box: CGSize) -> CGSize {
        guard content.width > 0, content.height > 0 else { return .zero }
        let scale = min(box.width / content.width, box.height / content.height)
        return CGSize(width: content.width * scale, height: content.height * scale)
    }
}

// A PencilKit canvas over the cropped picture with the system tool picker: pens, marker, eraser, colours, undo and
// redo. The binding holds the strokes in upright image pixels; the canvas works in its own points.
private struct DrawingCanvas: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    // Canvas points to upright image pixels.
    let toImage: CGAffineTransform
    @Binding var pickerInset: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = PKCanvasView()
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.drawingPolicy = .anyInput
        // What is drawn is what is sent; see `PhotoEditor.render`.
        canvas.overrideUserInterfaceStyle = .light
        canvas.isScrollEnabled = false
        canvas.delegate = context.coordinator
        canvas.accessibilityIdentifier = "drawingCanvas"
        context.coordinator.show(on: canvas)
        return canvas
    }

    func updateUIView(_ canvas: PKCanvasView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.load()
    }

    static func dismantleUIView(_ canvas: PKCanvasView, coordinator: Coordinator) {
        coordinator.hide()
    }

    @MainActor final class Coordinator: NSObject, PKCanvasViewDelegate, PKToolPickerObserver {
        var parent: DrawingCanvas
        let picker = PKToolPicker()
        private weak var canvas: PKCanvasView?
        private var loaded: CGAffineTransform?
        private var loading = false

        init(_ parent: DrawingCanvas) {
            self.parent = parent
            picker.colorUserInterfaceStyle = .light
            picker.overrideUserInterfaceStyle = .dark
        }

        func show(on canvas: PKCanvasView) {
            self.canvas = canvas
            picker.addObserver(canvas)
            picker.addObserver(self)
            picker.setVisible(true, forFirstResponder: canvas)
            load()
            Task { @MainActor in canvas.becomeFirstResponder() }
        }

        func hide() {
            guard let canvas else { return }
            picker.setVisible(false, forFirstResponder: canvas)
            picker.removeObserver(canvas)
            picker.removeObserver(self)
        }

        // A new layout maps the same strokes onto the canvas again.
        func load() {
            guard let canvas, loaded != parent.toImage else { return }
            loaded = parent.toImage
            loading = true
            canvas.drawing = parent.drawing.transformed(using: parent.toImage.inverted())
            loading = false
        }

        func canvasViewDrawingDidChange(_ canvas: PKCanvasView) {
            guard !loading, let toImage = loaded else { return }
            parent.drawing = canvas.drawing.transformed(using: toImage)
        }

        func toolPickerFramesObscuredDidChange(_ toolPicker: PKToolPicker) {
            guard let window = canvas?.window else { return }
            let obscured = toolPicker.frameObscured(in: window)
            parent.pickerInset = obscured.isNull || obscured.isEmpty ? 0 : max(0, window.bounds.maxY - obscured.minY - window.safeAreaInsets.bottom)
        }
    }
}
