import AVFoundation
import SwiftUI

// Trims a video: a strip of frames with start and end handles, a playhead, and a preview that loops the selection.
struct VideoEditor: View {
    let session: VideoEditSession
    let actions: EditorActions
    @State private var player: TrimPlayer
    @State private var frames: [CGImage] = []

    init(session: VideoEditSession, actions: EditorActions) {
        self.session = session
        self.actions = actions
        _player = State(initialValue: TrimPlayer(asset: session.asset, trim: session.trim))
    }

    var body: some View {
        VStack(spacing: 0) {
            EditorTopBar(actions: actions, finish: { player.stop(); actions.done(session.result) }) {
                VStack(spacing: 1) {
                    Text(MediaDuration.label(session.seconds)).font(.headline.monospacedDigit()).foregroundStyle(.white)
                    Text(session.estimate.label(seconds: session.seconds)).font(.caption).foregroundStyle(.white.opacity(0.7))
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("trimSummary")
            }
            PlayerSurface(player: player.player)
                .padding(.horizontal, 16).padding(.vertical, 20)
                .accessibilityHidden(true)
            TrimStrip(session: session, frames: frames, playhead: player.time) { time in
                player.scrub(to: time)
            } onCommit: {
                player.loop(session.trim)
            }
            .padding(.horizontal, 16)
            controls
        }
        .task { frames = await Self.frames(of: session.asset, duration: session.duration) }
        .onDisappear { player.stop() }
    }

    private var controls: some View {
        HStack(spacing: 20) {
            EditorToolButton(title: "Undo", systemImage: "arrow.uturn.backward") {
                session.undo()
                player.loop(session.trim)
            }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(!session.canUndo)
            EditorToolButton(title: player.playing ? "Pause" : "Play", systemImage: player.playing ? "pause.fill" : "play.fill") { player.toggle() }
                .keyboardShortcut(.space, modifiers: [])
                .accessibilityIdentifier("trimPlay")
            if actions.isEdited {
                Button("Revert") { player.stop(); actions.revert() }
                    .buttonStyle(.glass)
                    .frame(minHeight: 44)
                    .accessibilityHint("Goes back to the video as you picked it")
                    .accessibilityIdentifier("editorRevert")
            }
        }
        .padding(.vertical, 12)
    }

    // Evenly spaced frames for the strip, small enough to keep a long clip's strip cheap.
    private static func frames(of asset: AVAsset, duration: Double, count: Int = 10) async -> [CGImage] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 160)
        let times = (0..<count).map { CMTime(seconds: duration * (Double($0) + 0.5) / Double(count), preferredTimescale: 600) }
        var images: [CGImage] = []
        for await result in generator.images(for: times) {
            if let image = try? result.image { images.append(image) }
        }
        return images
    }
}

// Plays the selection over and over; dragging a handle pauses it and shows the frame under the handle.
@MainActor @Observable final class TrimPlayer {
    let player: AVPlayer
    private(set) var time: Double = 0
    private(set) var playing = false
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var ended: Task<Void, Never>?
    @ObservationIgnored private var trim: VideoTrim

    init(asset: AVAsset, trim: VideoTrim) {
        let item = AVPlayerItem(asset: asset)
        player = AVPlayer(playerItem: item)
        self.trim = trim
        time = trim.start
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.time = time.seconds }
        }
        ended = Task { [weak self, item] in
            for await _ in NotificationCenter.default.notifications(named: AVPlayerItem.didPlayToEndTimeNotification, object: item) {
                guard let self else { return }
                restart()
            }
        }
        loop(trim)
    }

    func loop(_ trim: VideoTrim) {
        self.trim = trim
        player.currentItem?.forwardPlaybackEndTime = trim.range.end
        if !(trim.range.containsTime(player.currentTime())) { player.seek(to: trim.range.start, toleranceBefore: .zero, toleranceAfter: .zero) }
    }

    func toggle() {
        if playing { player.pause(); playing = false; return }
        if player.currentTime() >= trim.range.end || player.currentTime() < trim.range.start { player.seek(to: trim.range.start) }
        player.play()
        playing = true
    }

    func scrub(to seconds: Double) {
        player.pause()
        playing = false
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        time = seconds
    }

    func stop() {
        player.pause()
        playing = false
        ended?.cancel()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
    }

    private func restart() {
        player.seek(to: trim.range.start, toleranceBefore: .zero, toleranceAfter: .zero)
        if playing { player.play() }
    }
}

private struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.playerLayer?.player = player
        view.playerLayer?.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) { view.playerLayer?.player = player }

    final class PlayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }
    }
}
