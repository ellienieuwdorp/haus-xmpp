import AVFoundation
import Observation
import SwiftUI

// One seek at a time: asking for a new frame before the last one is shown makes the player start over and show neither.
// Only the newest wish waits.
struct SeekQueue {
    struct Seek: Equatable {
        let seconds: Double
        // A drag shows the nearest frame there is; where it ends, exactly that one.
        let exact: Bool
    }

    private var running = false
    private var waiting: Seek?

    // What to start now, if anything.
    mutating func request(_ seek: Seek) -> Seek? {
        guard !running else { waiting = seek; return nil }
        running = true
        return seek
    }

    mutating func finished() -> Seek? {
        defer { waiting = nil }
        running = waiting != nil
        return waiting
    }
}

// Plays the selection over and over; dragging a handle pauses it and shows the frame under the handle.
@MainActor @Observable final class TrimPlayer {
    let player: AVPlayer
    private(set) var playing = false
    // Many times a second, so the strip hears it directly and no view observes it.
    @ObservationIgnored var onTime: ((Double) -> Void)?
    @ObservationIgnored private var seeks = SeekQueue()
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var ended: Task<Void, Never>?
    @ObservationIgnored private var trim: VideoTrim
    private static let dragTolerance = CMTime(value: 1, timescale: 10)
    // A drag moves up to 120 times a second. A frame this often still looks live and leaves the decoder idle in between.
    private static let dragPause = Duration.milliseconds(60)

    init(asset: AVAsset, trim: VideoTrim) {
        let item = AVPlayerItem(asset: asset)
        player = AVPlayer(playerItem: item)
        self.trim = trim
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.ticked(time) }
        }
        ended = Task { [weak self, item] in
            for await _ in NotificationCenter.default.notifications(named: AVPlayerItem.didPlayToEndTimeNotification, object: item) {
                guard let self else { return }
                seek(to: self.trim.start, exact: true)
                if playing { player.play() }
            }
        }
        loop(trim)
    }

    // Plays from the selection's start unless what is on screen is inside it.
    func loop(_ trim: VideoTrim) {
        self.trim = trim
        player.currentItem?.forwardPlaybackEndTime = trim.range.end
        if !trim.range.containsTime(player.currentTime()) { seek(to: trim.start, exact: true) }
    }

    func toggle() {
        if playing { pause(); return }
        if player.currentTime() >= trim.range.end || player.currentTime() < trim.range.start { seek(to: trim.start, exact: true) }
        play()
    }

    func play() {
        player.play()
        playing = true
    }

    func pause() {
        player.pause()
        if playing { playing = false }
    }

    func seek(to seconds: Double, exact: Bool) {
        start(seeks.request(.init(seconds: seconds, exact: exact)))
    }

    func stop() {
        pause()
        ended?.cancel()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
    }

    private func start(_ seek: SeekQueue.Seek?) {
        guard let seek else { return }
        let tolerance = seek.exact ? CMTime.zero : Self.dragTolerance
        player.seek(to: CMTime(seconds: seek.seconds, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor [weak self] in
                do { if !seek.exact { try await Task.sleep(for: Self.dragPause) } } catch { return }
                guard let self else { return }
                start(seeks.finished())
            }
        }
    }

    private func ticked(_ time: CMTime) {
        if playing { onTime?(time.seconds) }
    }
}

struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.playerLayer?.player = player
        view.playerLayer?.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        if view.playerLayer?.player !== player { view.playerLayer?.player = player }
    }

    final class PlayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }
    }
}
