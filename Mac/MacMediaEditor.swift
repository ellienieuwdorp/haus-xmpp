import AVFoundation
import AVKit
import Combine
import SwiftUI

extension View {
    // A sheet over the conversation; Done prepares the item again from its original, in its place, and Send waits.
    func macMediaEditor(state: MacComposerState, model: AppModel) -> some View {
        sheet(item: Binding(get: { state.editingItem.map(MacEditorRequest.init) }, set: { state.editingItem = $0?.id })) { request in
            if let item = state.tray.first(where: { $0.id == request.id }), let editable = item.editable {
                let account = model.accountID
                MacMediaEditor(source: editable.source, edit: editable.edit, isEdited: item.isEdited, limit: model.attachmentLimit) { edit in
                    state.editingItem = nil
                    if model.accountID == account { MacAttachmentIntake.edit(request.id, to: edit, in: state, model: model) }
                } onRevert: {
                    state.editingItem = nil
                    MacAttachmentIntake.revert(request.id, in: state)
                } onCancel: {
                    state.editingItem = nil
                }
            }
        }
    }
}

private struct MacEditorRequest: Identifiable {
    let id: UUID
}

// Crop, turn and draw on a photo with the shared crop stage and a small ink canvas, or trim a video with the
// player's own trimming controls. Return is Done and Escape is Cancel.
struct MacMediaEditor: View {
    let source: MediaSource
    let edit: MediaEdit?
    let isEdited: Bool
    let limit: Int
    let onDone: (MediaEdit?) -> Void
    let onRevert: () -> Void
    let onCancel: () -> Void

    @State private var photo: PhotoEditState?
    @State private var video: VideoEditSession?
    @State private var failed = false

    var body: some View {
        Group {
            if let photo {
                MacPhotoEditor(state: photo, strokes: edit?.image?.strokes, isEdited: isEdited, onDone: onDone, onRevert: onRevert, onCancel: onCancel)
            } else if let video {
                MacVideoTrimmer(session: video, isEdited: isEdited, onDone: onDone, onRevert: onRevert, onCancel: onCancel)
            } else {
                VStack(spacing: 16) {
                    Spacer()
                    if failed {
                        ContentUnavailableView("Can’t Open", systemImage: "exclamationmark.triangle", description: Text("This file could not be read."))
                    } else {
                        ProgressView()
                    }
                    Spacer()
                    HStack {
                        Spacer()
                        Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                    }
                }
                .padding(20)
            }
        }
        .frame(minWidth: 640, idealWidth: 760, minHeight: 520, idealHeight: 640)
        .task { await load() }
    }

    private func load() async {
        do {
            switch source.kind {
            case .image: photo = try await PhotoEditState.load(source, edit: edit?.image)
            case .video: video = try await VideoEditSession.load(source, trim: edit?.trim, limit: limit)
            case .file: failed = true
            }
        } catch {
            failed = true
        }
    }
}

// The player's trimming controls in place of a strip of our own; their Trim and Cancel buttons end the sheet.
struct MacVideoTrimmer: View {
    let session: VideoEditSession
    let isEdited: Bool
    let onDone: (MediaEdit?) -> Void
    let onRevert: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            TrimmingPlayer(session: session) { trimmed in
                if let trimmed {
                    session.setTrim(trimmed)
                    onDone(session.result)
                } else {
                    onCancel()
                }
            }
            .accessibilityLabel("Video")
            if isEdited {
                HStack {
                    Spacer()
                    Button("Revert", action: onRevert).accessibilityIdentifier("editorRevert")
                }
            }
        }
        .padding(20)
    }
}

private struct TrimmingPlayer: NSViewRepresentable {
    let session: VideoEditSession
    // Nil when trimming was cancelled.
    let onFinish: (VideoTrim?) -> Void

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        let item = AVPlayerItem(asset: session.asset)
        item.reversePlaybackEndTime = session.trim.range.start
        item.forwardPlaybackEndTime = session.trim.range.end
        view.player = AVPlayer(playerItem: item)
        let finish = onFinish, duration = session.duration
        Task { @MainActor [weak view] in
            // Trimming can begin only once the item is ready to play.
            guard await Self.settledStatus(of: item) == .readyToPlay, let view, view.canBeginTrimming else { return finish(nil) }
            let result = await view.beginTrimming()
            view.player?.pause()
            guard result == .okButton else { return finish(nil) }
            let start = item.reversePlaybackEndTime, end = item.forwardPlaybackEndTime
            finish(VideoTrim(start: start.isNumeric ? start.seconds : 0, end: end.isNumeric ? end.seconds : duration))
        }
        return view
    }

    // The item's status once it leaves `.unknown`, or `.failed` past the deadline. Combine's KVO publisher read as an
    // async sequence never delivers in this sheet, so a plain observation feeds the stream; its initial callback
    // carries a status set before it was registered.
    private static func settledStatus(of item: AVPlayerItem, deadline: Duration = .seconds(30)) async -> AVPlayerItem.Status {
        let (statuses, continuation) = AsyncStream.makeStream(of: AVPlayerItem.Status.self)
        let observation = item.observe(\.status, options: [.initial, .new]) { item, _ in continuation.yield(item.status) }
        let timeout = Task {
            // Cancelled once the status settles; then nothing is yielded.
            try await Task.sleep(for: deadline)
            continuation.yield(.failed)
        }
        defer {
            observation.invalidate()
            timeout.cancel()
            continuation.finish()
        }
        for await status in statuses where status != .unknown { return status }
        return .failed
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player?.pause() }
}
