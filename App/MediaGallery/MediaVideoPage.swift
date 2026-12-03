import AVFoundation
import MessageStore
import UIKit
import os

// A video from the plaintext cache file, as Quick Look plays it. The controls live in the gallery's bottom bar; the
// page pauses when it leaves the screen, and the audio session is in the playback category only while it plays.
final class MediaVideoPage: MediaGalleryPage {
    private let playerView = GalleryPlayerView()
    private let poster = UIImageView()
    private let state = MediaVideoState()
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: (any NSObjectProtocol)?

    override var isVideo: Bool { true }
    override var allowsDismiss: Bool { !state.scrubbing }
    override var video: MediaVideoState? { player == nil ? nil : state }
    override var accessibleView: UIView { playerView }
    override var durationLabel: String? { state.duration > 0 ? MediaDuration.spokenLabel(state.duration) : nil }

    override func viewDidLoad() {
        poster.contentMode = .scaleAspectFit
        for view in [poster, playerView] as [UIView] {
            view.frame = self.view.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            self.view.addSubview(view)
        }
        playerView.playerLayer.videoGravity = .resizeAspect
        playerView.isAccessibilityElement = true
        playerView.accessibilityTraits = .startsMediaSession
        playerView.accessibilityIdentifier = "mediaGallery.page"
        playerView.onAccessibilityScroll = { [weak self] direction in self?.host?.pageAccessibilityScroll(direction) ?? false }
        state.toggle = { [weak self] in self?.togglePlayback() }
        state.seek = { [weak self] seconds in self?.seek(to: seconds) }
        super.viewDidLoad()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        observePlayer()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        pause()
        stopObservingPlayer()
    }

    override func showFile(_ url: URL) {
        let mediaType = item.attachment?.mediaType ?? "video/mp4"
        let player = AVPlayer(playerItem: AVPlayerItem(asset: AVURLAsset(url: url, mediaType: mediaType)))
        player.actionAtItemEnd = .pause
        self.player = player
        playerView.playerLayer.player = player
        if let cached = AttachmentThumbnails.cached(for: url) { poster.image = cached }
        state.duration = AttachmentThumbnails.cachedDuration(for: url) ?? 0
        Task { [weak self] in
            let image = await AttachmentThumbnails.image(for: url, mediaType: mediaType)
            let duration = await AttachmentThumbnails.duration(for: url, mediaType: mediaType)
            guard let self, file == url, model.accountID == item.message.accountID else { return }
            if poster.image == nil { poster.image = image }
            if let duration { state.duration = duration }
            host?.pageChanged(self)
        }
        if viewIfLoaded?.window != nil { observePlayer() }
    }

    override func displayedMediaRect(in target: UIView) -> CGRect? {
        let video = playerView.playerLayer.videoRect
        if !video.isEmpty { return playerView.convert(video, to: target) }
        guard let size = poster.image?.size, size.width > 0, size.height > 0 else { return nil }
        return poster.convert(AVMakeRect(aspectRatio: size, insideRect: poster.bounds), to: target)
    }

    override func togglePlayback() {
        if state.isPlaying { pause() } else { play() }
    }

    private func play() {
        guard let player else { return }
        if let item = player.currentItem, item.duration.isNumeric, item.currentTime() >= item.duration { player.seek(to: .zero) }
        Self.audio(playing: true)
        player.play()
        state.isPlaying = true
        host?.pageChanged(self)
    }

    private func pause() {
        guard state.isPlaying else { return }
        player?.pause()
        state.isPlaying = false
        Self.audio(playing: false)
        host?.pageChanged(self)
    }

    // Paused, the session goes back to the default category, so other apps' audio resumes and the mute switch silences
    // the app again. A refused change leaves playback to the current category.
    private static func audio(playing: Bool) {
        let session = AVAudioSession.sharedInstance()
        do {
            if playing {
                try session.setCategory(.playback, mode: .moviePlayback)
                try session.setActive(true)
            } else {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
                try session.setCategory(.soloAmbient)
            }
        } catch {
            Logger(subsystem: "haus.xmpp.ios", category: "media").error("Audio session change failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func seek(to seconds: Double) {
        state.time = seconds
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func observePlayer() {
        guard let player, timeObserver == nil else { return }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.state.scrubbing else { return }
                self.state.time = time.seconds.isFinite ? time.seconds : 0
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem,
                                                             queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pause() }
        }
    }

    private func stopObservingPlayer() {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        timeObserver = nil
        endObserver = nil
    }
}

// The player's layer, which VoiceOver reads as the page and which pages the gallery on a three-finger swipe.
final class GalleryPlayerView: UIView {
    let playerLayer = AVPlayerLayer()
    var onAccessibilityScroll: (UIAccessibilityScrollDirection) -> Bool = { _ in false }
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool { onAccessibilityScroll(direction) }

    override func layoutSubviews() {
        super.layoutSubviews()
        if playerLayer.superlayer == nil { layer.addSublayer(playerLayer) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}
