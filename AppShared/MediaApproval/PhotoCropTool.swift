import SwiftUI

// Crop, turn, mirror and straighten over the whole screen. Cancel puts back what was there when it opened.
struct PhotoCropTool: View {
    let state: PhotoEditState
    let onDone: () -> Void
    let onCancel: () -> Void
    @Environment(\.verticalSizeClass) private var height

    private static let shapes: [(name: String, ratio: CGFloat)] = [("Square", 1), ("4:3", 4.0 / 3), ("16:9", 16.0 / 9)]

    var body: some View {
        ZStack(alignment: .bottom) {
            CropStageSurface(state: state, insets: EdgeInsets(top: height == .compact ? 16 : 76, leading: 24, bottom: 172, trailing: 24))
                .ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    if !state.isUncut {
                        Button("Reset") { state.reset() }
                            .buttonStyle(.glass)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("cropReset")
                    }
                }
                .padding(.horizontal, 16).padding(.top, 8)
                Spacer()
                StraightenDial(state: state)
                controls.padding(.top, 14).padding(.bottom, 8)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            Button(action: onCancel) { Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)) }
                .buttonStyle(CircularGlassButtonStyle(diameter: 44, tinted: false))
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Cancel crop").accessibilityIdentifier("editorCancel")
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                MediaToolButton(title: "Rotate", systemImage: "rotate.left") { state.rotate() }.accessibilityIdentifier("editorRotate")
                MediaToolButton(title: "Mirror", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") { state.mirror() }
                    .accessibilityIdentifier("editorMirror")
                shapeMenu
            }
            .padding(.horizontal, 6)
            .glassEffect(.regular, in: Capsule())
            Spacer(minLength: 8)
            Button(action: onDone) { Image(systemName: "checkmark").font(.system(size: 17, weight: .bold)) }
                .buttonStyle(CircularGlassButtonStyle(diameter: 44))
                .keyboardShortcut(.defaultAction)
                .accessibilityLabel("Done").accessibilityIdentifier("editorDone")
        }
        .padding(.horizontal, 16)
    }

    private var shapeMenu: some View {
        Menu {
            Button("Original") { state.shape(nil) }
            ForEach(Self.shapes, id: \.name) { shape in
                let upright = !state.isLandscape && shape.ratio != 1
                Button(upright ? String(shape.name.split(separator: ":").reversed().joined(separator: ":")) : shape.name) {
                    state.shape(upright ? 1 / shape.ratio : shape.ratio)
                }
            }
        } label: {
            MediaToolIcon(systemImage: "aspectratio")
        }
        .accessibilityLabel("Aspect ratio").accessibilityIdentifier("editorShape")
    }
}

// A labelled icon control for the editor's bars: icon only, at least 44 points.
struct MediaToolButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { MediaToolIcon(systemImage: systemImage) }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
    }
}

struct MediaToolIcon: View {
    let systemImage: String
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(Color.white.opacity(isEnabled ? 1 : 0.35))
            .frame(width: 48, height: 44)
            .contentShape(Rectangle())
    }
}
