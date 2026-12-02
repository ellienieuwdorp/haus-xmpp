import AVFoundation
import SwiftUI

// Edits one tray item before it is sent: crop, turn and draw on a photo, or trim a video. Black behind the picture as
// in the photo viewer, Cancel and Done at the top, the tools at the bottom. Return is Done and Escape is Cancel.
struct MediaEditorView: View {
    let source: MediaSource
    let edit: MediaEdit?
    // The item already carries an edit, so Revert is offered.
    let isEdited: Bool
    let limit: Int
    // Nil when the result is the original as it came.
    let onDone: (MediaEdit?) -> Void
    let onRevert: () -> Void
    let onCancel: () -> Void

    @State private var photo: PhotoEditState?
    @State private var video: VideoEditSession?
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let photo {
                PhotoEditor(state: photo, strokes: edit?.image?.strokes, actions: actions)
            } else if let video {
                VideoEditor(session: video, actions: actions)
            } else {
                VStack(spacing: 0) {
                    EditorTopBar(actions: actions, canFinish: false) { EmptyView() }
                    Spacer()
                    if failed {
                        ContentUnavailableView("Can’t Open", systemImage: "exclamationmark.triangle", description: Text("This file could not be read."))
                    } else {
                        ProgressView().controlSize(.large)
                    }
                    Spacer()
                }
            }
        }
        .statusBarHidden()
        .task { await load() }
    }

    private var actions: EditorActions {
        EditorActions(isEdited: isEdited, done: onDone, revert: onRevert, cancel: onCancel)
    }

    private func load() async {
        do {
            switch source.kind {
            case .image: photo = try await PhotoEditState.load(source, edit: edit?.image)
            case .video: video = try await VideoEditSession.load(source, trim: edit?.trim, limit: limit)
            }
        } catch {
            failed = true
        }
    }
}

struct EditorActions {
    let isEdited: Bool
    let done: (MediaEdit?) -> Void
    let revert: () -> Void
    let cancel: () -> Void
}

// Cancel and Done in the corners and the editor's own controls between them.
struct EditorTopBar<Center: View>: View {
    let actions: EditorActions
    var canFinish = true
    var finish: () -> Void = {}
    @ViewBuilder let center: () -> Center

    var body: some View {
        HStack(spacing: 12) {
            Button(action: actions.cancel) { Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)) }
                .buttonStyle(CircularGlassButtonStyle(diameter: 44, tinted: false))
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Cancel")
                .accessibilityIdentifier("editorCancel")
            Spacer(minLength: 0)
            center()
            Spacer(minLength: 0)
            Button(action: finish) { Image(systemName: "checkmark").font(.system(size: 17, weight: .bold)) }
                .buttonStyle(CircularGlassButtonStyle(diameter: 44))
                .keyboardShortcut(.defaultAction)
                .disabled(!canFinish)
                .accessibilityLabel("Done")
                .accessibilityIdentifier("editorDone")
        }
        .padding(.horizontal, 16).padding(.top, 8)
    }
}

// A labelled icon control for the editor's bars: icon only, at least 44 points.
struct EditorToolButton: View {
    let title: String
    let systemImage: String
    var selected = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(selected ? Color.black : Color.white.opacity(isEnabled ? 1 : 0.35))
                .frame(width: 44, height: 44)
                .background { if selected { Circle().fill(.white) } }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
