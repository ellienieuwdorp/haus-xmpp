import PencilKit
import SwiftUI

// A PencilKit canvas over the cropped picture with the system tool picker: pens, marker, eraser and colours. The binding holds the strokes in upright image pixels; the canvas works in its own points.
struct DrawingCanvas: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    // Canvas points to upright image pixels.
    let toImage: CGAffineTransform
    @Binding var pickerInset: CGFloat
    let undo: UndoManager

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = InkView()
        canvas.undo = undo
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.drawingPolicy = .anyInput
        // What is drawn is what is sent; see `PhotoInk`.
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

    // The window's undo history also holds the caption's typing.
    private final class InkView: PKCanvasView {
        var undo: UndoManager?
        override var undoManager: UndoManager? { undo }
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
