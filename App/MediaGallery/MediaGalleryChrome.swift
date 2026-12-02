import Photos
import SwiftUI
import UIKit

// What the gallery's controls show for the current item, and what they do.
@MainActor @Observable
final class MediaGalleryChrome {
    enum Saving: Equatable { case idle, saving, saved, failed }

    var visible = true
    var caption = ""
    var byline = ""
    var file: URL?
    var isVideo = false
    var saving = Saving.idle
    var video: MediaVideoState?
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored var share: (UIView?) -> Void = { _ in }

    // The cache file's exact bytes, so a saved photo keeps its format and metadata.
    func save() {
        guard let file, saving == .idle else { return }
        saving = .saving
        let resource: PHAssetResourceType = isVideo ? .video : .photo
        Task {
            var saved = false
            if await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized {
                // PhotoKit runs the block on its own queue, so it must not inherit the main actor.
                saved = (try? await PHPhotoLibrary.shared().performChanges { @Sendable in
                    PHAssetCreationRequest.forAsset().addResource(with: resource, fileURL: file, options: nil)
                }) != nil
            }
            UINotificationFeedbackGenerator().notificationOccurred(saved ? .success : .error)
            saving = saved ? .saved : .failed
            UIAccessibility.post(notification: .announcement, argument: saveLabel)
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            saving = .idle
        }
    }

    var saveLabel: String {
        switch saving {
        case .idle, .saving: "Save to Photos"
        case .saved: "Saved to Photos"
        case .failed: "Could not save. Allow adding photos in Settings."
        }
    }

    var saveSymbol: String {
        switch saving {
        case .idle, .saving: "square.and.arrow.down"
        case .saved: "checkmark"
        case .failed: "exclamationmark.triangle"
        }
    }
}

// A video page's player, as its controls see it.
@MainActor @Observable
final class MediaVideoState {
    var isPlaying = false
    var time: Double = 0
    var duration: Double = 0
    var scrubbing = false
    @ObservationIgnored var toggle: () -> Void = {}
    @ObservationIgnored var seek: (Double) -> Void = { _ in }
}

struct MediaGalleryTopBar: View {
    let chrome: MediaGalleryChrome
    @State private var shareAnchor = ShareAnchor()

    var body: some View {
        HStack(spacing: 12) {
            Button { chrome.close() } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Close")
                .accessibilityIdentifier("mediaGallery.close")
            Spacer(minLength: 0)
            Button { chrome.save() } label: { Image(systemName: chrome.saveSymbol).contentTransition(.symbolEffect(.replace)) }
                .accessibilityLabel(chrome.saveLabel)
                .disabled(chrome.file == nil || chrome.saving == .saving)
            Button { chrome.share(shareAnchor.view) } label: { Image(systemName: "square.and.arrow.up") }
                .accessibilityLabel("Share")
                .disabled(chrome.file == nil)
                .background { ShareAnchorView(anchor: shareAnchor) }
        }
        .font(.system(size: 17, weight: .semibold))
        .buttonStyle(CircularGlassButtonStyle(diameter: 44, tinted: false))
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

struct MediaGalleryBottomBar: View {
    let chrome: MediaGalleryChrome

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let video = chrome.video { MediaVideoControls(state: video) }
            VStack(alignment: .leading, spacing: 4) {
                if !chrome.caption.isEmpty {
                    Text(chrome.caption)
                        .font(.body)
                        .lineLimit(6)
                        .accessibilityIdentifier("mediaGallery.caption")
                }
                Text(chrome.byline)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("mediaGallery.byline")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }
}

private struct MediaVideoControls: View {
    let state: MediaVideoState

    var body: some View {
        HStack(spacing: 12) {
            Button { state.toggle() } label: { Image(systemName: state.isPlaying ? "pause.fill" : "play.fill") }
                .font(.system(size: 17, weight: .semibold))
                .buttonStyle(CircularGlassButtonStyle(diameter: 44, tinted: false))
                .accessibilityLabel(state.isPlaying ? "Pause" : "Play")
                .accessibilityIdentifier("mediaGallery.playPause")
            Text(MediaDuration.label(state.time))
                .accessibilityHidden(true)
            Slider(value: Binding(get: { state.time }, set: { state.seek($0) }), in: 0...max(state.duration, 0.1)) { editing in
                state.scrubbing = editing
            }
            .accessibilityLabel("Position")
            .accessibilityValue("\(MediaDuration.spokenLabel(state.time)) of \(MediaDuration.spokenLabel(state.duration))")
            Text("-" + MediaDuration.label(max(0, state.duration - state.time)))
                .accessibilityHidden(true)
        }
        .font(.footnote.monospacedDigit())
        .foregroundStyle(.secondary)
    }
}

// The share sheet's popover anchor on iPad: the Share button's own UIKit frame.
@MainActor
private final class ShareAnchor {
    weak var view: UIView?
}

private struct ShareAnchorView: UIViewRepresentable {
    let anchor: ShareAnchor

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        anchor.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { anchor.view = view }
}
