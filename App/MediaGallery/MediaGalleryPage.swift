import MessageStore
import SwiftUI
import UIKit

@MainActor
protocol MediaGalleryPageHost: AnyObject {
    func pageTapped()
    // The page's file arrived or its player changed what the controls show.
    func pageChanged(_ page: MediaGalleryPage)
    func pageAccessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool
}

// One item of the gallery. Until its file is downloaded it shows the download state and a Download button; the file
// arrives through the model's `attachmentFiles`, as it does for the timeline.
@MainActor
class MediaGalleryPage: UIViewController, UIGestureRecognizerDelegate {
    let item: ChatLibraryItem
    let model: AppModel
    weak var host: (any MediaGalleryPageHost)?
    private(set) var file: URL?
    let singleTap = UITapGestureRecognizer()
    private let status: MediaPageStatus
    private lazy var statusHost = UIHostingController(rootView: MediaDownloadStatusView(status: status))
    private var observation: GalleryObservation?
    private var reportedShown = false

    static func make(_ item: ChatLibraryItem, model: AppModel, host: any MediaGalleryPageHost) -> MediaGalleryPage {
        let page = item.attachment?.isVideo == true ? MediaVideoPage(item: item, model: model) : MediaPhotoPage(item: item, model: model)
        page.host = host
        return page
    }

    init(item: ChatLibraryItem, model: AppModel) {
        self.item = item
        self.model = model
        status = MediaPageStatus(item: item)
        super.init(nibName: nil, bundle: nil)
        status.download = { [weak self] in
            guard let self else { return }
            self.model.downloadAttachment(of: self.item)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    var isVideo: Bool { false }
    // False while the page's own gesture owns a drag: a zoomed photo, a scrubbed video.
    var allowsDismiss: Bool { true }
    var video: MediaVideoState? { nil }
    var durationLabel: String? { nil }
    // The element VoiceOver reads for the page.
    var accessibleView: UIView { view }

    // The rect the media is drawn in, in `target`'s coordinates; nil while nothing is drawn.
    func displayedMediaRect(in target: UIView) -> CGRect? { nil }
    func showFile(_ url: URL) {}
    func togglePlayback() {}

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        singleTap.addTarget(self, action: #selector(tapped))
        singleTap.delegate = self
        view.addGestureRecognizer(singleTap)
        statusHost.view.backgroundColor = .clear
        statusHost.safeAreaRegions = []
        statusHost.sizingOptions = .intrinsicContentSize
        statusHost.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(statusHost)
        view.addSubview(statusHost.view)
        NSLayoutConstraint.activate([
            statusHost.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusHost.view.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            statusHost.view.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48),
        ])
        statusHost.didMove(toParent: self)
        refresh()
        observation = GalleryObservation(read: { [weak self] in
            guard let self else { return }
            _ = model.localFile(for: item)
            _ = model.attachmentDownloads[item.id]
        }, changed: { [weak self] in self?.refresh() })
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard !reportedShown else { return }
        reportedShown = true
        model.libraryItemsShown([item], in: item.message.chatID)
    }

    private func refresh() {
        guard model.accountID == item.message.accountID else { return }
        let url = model.localFile(for: item)
        status.state = model.attachmentDownloads[item.id]
        status.hasFile = url != nil
        statusHost.view.isHidden = url != nil
        guard let url, url != file else { return }
        file = url
        showFile(url)
        host?.pageChanged(self)
    }

    @objc private func tapped() { host?.pageTapped() }

    // A tap on the Download button downloads; it does not also toggle the controls.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        gesture !== singleTap || statusHost.view.isHidden || touch.view?.isDescendant(of: statusHost.view) != true
    }
}

@MainActor @Observable
final class MediaPageStatus {
    let isVideo: Bool
    let sizeLabel: String?
    let canDownload: Bool
    var hasFile = false
    var state: AttachmentDownloadState?
    @ObservationIgnored var download: () -> Void = {}

    init(item: ChatLibraryItem) {
        isVideo = item.attachment?.isVideo == true
        let size = item.attachment?.size ?? 0
        sizeLabel = size > 0 ? ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) : nil
        canDownload = item.attachment?.url != nil && item.attachment?.uploadState == nil
    }
}

private struct MediaDownloadStatusView: View {
    let status: MediaPageStatus

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: status.isVideo ? "video" : "photo")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            switch status.state {
            case .loading:
                ProgressView()
                Text("Downloading…").foregroundStyle(.secondary)
            case .mismatch:
                Text("This file doesn’t match its message.").foregroundStyle(.secondary)
            case .tooLarge:
                Text("Too large to download").foregroundStyle(.secondary)
            case .failed:
                Text("Couldn’t download").foregroundStyle(.secondary)
                downloadButton("Try Again")
            case .tapToDownload, nil:
                if status.canDownload { downloadButton(status.sizeLabel.map { "Download · \($0)" } ?? "Download") }
            }
        }
        .multilineTextAlignment(.center)
        .padding()
        .opacity(status.hasFile ? 0 : 1)
    }

    private func downloadButton(_ title: String) -> some View {
        Button(title) { status.download() }
            .buttonStyle(.glass)
            .controlSize(.large)
            .accessibilityIdentifier("mediaGallery.download")
    }
}

// A scroll view VoiceOver reads as the page, which pages the gallery on a three-finger swipe.
final class GalleryZoomView: UIScrollView {
    var onAccessibilityScroll: (UIAccessibilityScrollDirection) -> Bool = { _ in false }
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool { onAccessibilityScroll(direction) }
}

// A zoomable photo. It shows the in-memory thumbnail at once, then the image decoded off the main thread at up to the
// screen's pixels at full zoom, only while the page is on screen; nothing decoded is written anywhere.
final class MediaPhotoPage: MediaGalleryPage, UIScrollViewDelegate {
    static let maximumZoom: CGFloat = 4
    private let scroll = GalleryZoomView()
    private let imageView = UIImageView()
    private let doubleTap = UITapGestureRecognizer()
    private var fittedBounds: CGSize = .zero
    private var showsFullImage = false
    private var decoding: Task<Void, Never>?
    // An animated image moves while its page is on screen; with Reduce Motion it waits for the play button.
    private var playing: Task<Void, Never>?
    private var moves = false
    private let playButton = UIButton(configuration: .glass())

    override var allowsDismiss: Bool { scroll.zoomScale <= scroll.minimumZoomScale + 0.01 }
    override var accessibleView: UIView { scroll }

    override func viewDidLoad() {
        scroll.delegate = self
        scroll.maximumZoomScale = Self.maximumZoom
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.decelerationRate = .fast
        scroll.frame = view.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.isAccessibilityElement = true
        scroll.accessibilityTraits = .image
        scroll.accessibilityIdentifier = "mediaGallery.page"
        scroll.onAccessibilityScroll = { [weak self] direction in self?.host?.pageAccessibilityScroll(direction) ?? false }
        imageView.contentMode = .scaleAspectFit
        scroll.addSubview(imageView)
        view.addSubview(scroll)
        doubleTap.numberOfTapsRequired = 2
        doubleTap.addTarget(self, action: #selector(doubleTapped))
        scroll.addGestureRecognizer(doubleTap)
        addPlayButton()
        super.viewDidLoad()
        singleTap.require(toFail: doubleTap)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if scroll.bounds.size != fittedBounds { fitImage() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        decodeFullImage()
        playAnimation(asked: false)
    }

    // Off screen the page keeps only the thumbnail: a neighbour holds no full-size bitmap.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        decoding?.cancel()
        decoding = nil
        playing?.cancel()
        playing = nil
        scroll.setZoomScale(scroll.minimumZoomScale, animated: false)
        guard showsFullImage, let file, let thumbnail = AttachmentThumbnails.cached(for: file) else { return }
        showsFullImage = false
        setImage(thumbnail)
    }

    override func showFile(_ url: URL) {
        if let thumbnail = AttachmentThumbnails.cached(for: url) {
            setImage(thumbnail)
        } else {
            let mediaType = item.attachment?.mediaType ?? "image/jpeg"
            Task { [weak self] in
                let thumbnail = await AttachmentThumbnails.image(for: url, mediaType: mediaType)
                guard let self, let thumbnail, file == url, imageView.image == nil, model.accountID == item.message.accountID else { return }
                setImage(thumbnail)
            }
        }
        if viewIfLoaded?.window != nil { decodeFullImage(); playAnimation(asked: false) }
    }

    override func togglePlayback() {
        if !playButton.isHidden { return playAnimation(asked: true) }
        guard moves else { return }
        playing?.cancel()
        playButton.isHidden = false
    }

    private func addPlayButton() {
        playButton.configuration?.image = UIImage(systemName: "play.fill")
        playButton.configuration?.cornerStyle = .capsule
        playButton.configuration?.baseForegroundColor = .label
        playButton.accessibilityLabel = "Play"
        playButton.accessibilityIdentifier = "mediaGallery.play"
        playButton.isHidden = true
        playButton.addAction(UIAction { [weak self] _ in self?.playAnimation(asked: true) }, for: .primaryActionTriggered)
        playButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(playButton)
        let side = MediaOverlay.playDiameter
        NSLayoutConstraint.activate([
            playButton.centerXAnchor.constraint(equalTo: view.centerXAnchor), playButton.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            playButton.widthAnchor.constraint(equalToConstant: side), playButton.heightAnchor.constraint(equalToConstant: side),
        ])
    }

    private func playAnimation(asked: Bool) {
        playing?.cancel()
        guard let file else { return }
        playing = Task { [weak self] in
            let frames = AnimatedImageFrames(file: file)
            guard await frames.count > 1, !Task.isCancelled else { return }
            let starts = asked || AnimatedImagePlayback.startsByItself
            self?.playButton.isHidden = starts
            guard starts else { return }
            self?.moves = true
            self?.decoding?.cancel()
            // With Reduce Motion it stops again by itself, as a tap on the picture doesn't stop it.
            await AnimatedImagePlayback.play(frames, upTo: AnimatedImagePlayback.startsByItself ? nil : AnimatedImagePlayback.timeInChat,
                                             while: { asked || AnimatedImagePlayback.startsByItself },
                                             show: { self?.setImage(UIImage(cgImage: $0)) })
            if !Task.isCancelled { self?.playButton.isHidden = false }
        }
    }

    override func displayedMediaRect(in target: UIView) -> CGRect? {
        imageView.image == nil ? nil : imageView.convert(imageView.bounds, to: target)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centre() }

    private func decodeFullImage() {
        guard !showsFullImage, decoding == nil, let file else { return }
        guard let screen = view.window?.windowScene?.screen else { return }
        let side = max(screen.bounds.width, screen.bounds.height) * screen.scale
        let maxPixels = Int(side * Self.maximumZoom), account = item.message.accountID
        decoding = Task { [weak self] in
            let image = await MediaPhotoPage.decode(file, maxPixels: maxPixels)
            guard let self, !Task.isCancelled else { return }
            decoding = nil
            guard let image, self.file == file, model.accountID == account else { return }
            showsFullImage = true
            setImage(image)
        }
    }

    private nonisolated static func decode(_ url: URL, maxPixels: Int) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                  ] as CFDictionary) else { return nil }
            return UIImage(cgImage: image)
        }.value
    }

    // A sharper copy of the same picture keeps the frame and zoom; another shape fits anew.
    private func setImage(_ image: UIImage) {
        let previous = imageView.image?.size
        imageView.image = image
        if let previous, previous.height > 0, image.size.height > 0,
           abs(previous.width / previous.height - image.size.width / image.size.height) < 0.01 { return }
        fitImage()
    }

    private func fitImage() {
        let bounds = scroll.bounds.size
        fittedBounds = bounds
        scroll.zoomScale = 1
        guard let size = imageView.image?.size, size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        imageView.frame = CGRect(origin: .zero, size: fitted)
        scroll.contentSize = fitted
        centre()
        scroll.contentOffset = CGPoint(x: -scroll.contentInset.left, y: -scroll.contentInset.top)
    }

    private func centre() {
        let bounds = scroll.bounds.size, content = scroll.contentSize
        let x = max(0, (bounds.width - content.width) / 2), y = max(0, (bounds.height - content.height) / 2)
        scroll.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    // To the tapped point at the zoom that fills the screen (at least double), or back to the whole photo.
    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        let animated = !UIAccessibility.isReduceMotionEnabled
        guard allowsDismiss else { return scroll.setZoomScale(scroll.minimumZoomScale, animated: animated) }
        let bounds = scroll.bounds.size, fitted = imageView.bounds.size
        guard fitted.width > 0, fitted.height > 0 else { return }
        let fill = max(bounds.width / fitted.width, bounds.height / fitted.height)
        let scale = min(Self.maximumZoom, max(2, fill))
        let point = tap.location(in: imageView)
        let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
        scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: animated)
    }
}
