import UIKit

// What lies over a photo or video in a bubble: the footer's scrim when no caption follows it, and a video's play mark
// and length. It owns the constraint that takes captionless media down to the bubble's bottom edge, in place of the one
// that puts the footer after the text.
@MainActor
final class BubbleMediaOverlay {
    let footerScrim = MediaScrimView()
    let playGlyph = MediaPlayGlyph()
    let durationBadge = MediaDurationBadge()
    let uploadRing = MediaUploadRing()
    // Read from the video's file; nil until then and for anything else.
    private(set) var duration: TimeInterval?
    private var reachesBottom: NSLayoutConstraint?
    private var besideFooter: NSLayoutConstraint?
    private var aboveCaption: NSLayoutConstraint?
    private var atTop: NSLayoutConstraint?
    private var shown: (id: String?, video: URL?)
    private weak var media: UIView?

    // Inside the media's area, so all of it is clipped with the media; the footer stays the bubble's.
    func install(in area: UIView, media: UIView, bubble: UIView, footer: UIView) {
        self.media = media
        for view in [playGlyph, uploadRing, durationBadge, footerScrim] as [UIView] {
            view.isHidden = true
            area.addSubview(view)
        }
        let padding = MediaOverlay.padding
        reachesBottom = area.bottomAnchor.constraint(equalTo: bubble.bottomAnchor)
        besideFooter = durationBadge.centerYAnchor.constraint(equalTo: footer.centerYAnchor)
        aboveCaption = durationBadge.bottomAnchor.constraint(equalTo: media.bottomAnchor, constant: padding.height - MediaOverlay.bottomInset)
        atTop = durationBadge.topAnchor.constraint(equalTo: media.topAnchor, constant: MediaOverlay.bottomInset - padding.height)
        NSLayoutConstraint.activate([
            playGlyph.centerXAnchor.constraint(equalTo: media.centerXAnchor), playGlyph.centerYAnchor.constraint(equalTo: media.centerYAnchor),
            uploadRing.centerXAnchor.constraint(equalTo: media.centerXAnchor), uploadRing.centerYAnchor.constraint(equalTo: media.centerYAnchor),
            durationBadge.leadingAnchor.constraint(equalTo: area.leadingAnchor, constant: 12 - padding.width),
            durationBadge.trailingAnchor.constraint(lessThanOrEqualTo: area.trailingAnchor, constant: -12),
            footerScrim.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: -padding.width),
            footerScrim.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: padding.width),
            footerScrim.topAnchor.constraint(equalTo: footer.topAnchor, constant: -padding.height),
            footerScrim.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: padding.height),
        ])
    }

    // Captionless media reaches the bubble's bottom with the footer over it; otherwise the footer follows the text. The
    // media takes the bubble's corners where it reaches them. An album's tile is too narrow for a footer and a length on
    // one line.
    func place(reachingBottom: Bool, footerAfterText: NSLayoutConstraint, in bubble: BubbleMediaCorners, of row: TimelineRow) {
        media?.cornerConfiguration = .bubbleMedia(bubble.covering(belowQuote: row.message.reply != nil, reachesBottom: reachingBottom))
        let isTile = row.album != nil
        NSLayoutConstraint.deactivate([footerAfterText, reachesBottom, besideFooter, aboveCaption, atTop].compactMap { $0 })
        let badge = isTile ? atTop : reachingBottom ? besideFooter : aboveCaption
        NSLayoutConstraint.activate([reachingBottom ? reachesBottom : footerAfterText, badge].compactMap { $0 })
        footerScrim.isHidden = !reachingBottom || !row.showsFooter
        playGlyph.transform = isTile ? CGAffineTransform(scaleX: MediaOverlay.tilePlayScale, y: MediaOverlay.tilePlayScale) : .identity
    }

    // Below text the star keeps its slot, so starring never widens the bubble. Over media the scrim hugs the ink, so an
    // unstarred footer drops the slot; the footer is pinned at its trailing edge, so a star grows it and the scrim
    // leftward and the time and receipt stay put. Called after `place`.
    func show(star: UIView, starred: Bool) {
        star.alpha = starred ? 1 : 0
        star.isHidden = !starred && !footerScrim.isHidden
    }

    // `read` gets a length read after the call, only while the overlay still shows that message's video.
    func show(video attachment: TimelineAttachment?, of id: String?, read: @escaping (TimeInterval) -> Void) {
        let video = attachment?.localURL
        shown = (id, video)
        playGlyph.isHidden = video == nil
        showDuration(video.flatMap(AttachmentThumbnails.cachedDuration(for:)))
        guard let video, let mediaType = attachment?.mediaType, duration == nil else { return }
        Task { [weak self] in
            let seconds = await AttachmentThumbnails.duration(for: video, mediaType: mediaType)
            guard let self, let seconds, shown.id == id, shown.video == video else { return }
            showDuration(seconds)
            read(seconds)
        }
    }

    // While an outgoing photo or video uploads, a ring takes the play mark's place.
    func show(upload fraction: Double?) {
        uploadRing.isHidden = fraction == nil
        playGlyph.alpha = fraction == nil ? 1 : 0
        if let fraction { uploadRing.fraction = fraction }
    }

    private func showDuration(_ seconds: TimeInterval?) {
        duration = seconds
        durationBadge.isHidden = seconds == nil
        durationBadge.text = seconds.map(MediaDuration.label)
    }
}

// A bubble's photo or video. An animated image moves while its cell is on screen; one that rests carries the play mark,
// and a tap opens it playing.
@MainActor
final class BubbleMediaView: UIImageView {
    private let playGlyph = MediaPlayGlyph()
    private var attachment: TimelineAttachment?
    private var playing: Task<Void, Never>?
    // Set as the cell comes on screen and leaves it.
    var isOnScreen = false { didSet { if isOnScreen != oldValue { play() } } }

    init() {
        super.init(frame: .zero)
        playGlyph.isHidden = true
        addSubview(playGlyph)
        NSLayoutConstraint.activate([playGlyph.centerXAnchor.constraint(equalTo: centerXAnchor), playGlyph.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { playing?.cancel() }

    // The cell is configured again whenever its message changes; a file already shown keeps moving.
    func show(_ attachment: TimelineAttachment?, spinner: UIActivityIndicatorView) {
        spinner.stopAnimating()
        let url = attachment?.showsPreview == true ? attachment?.localURL : nil
        guard url != self.attachment?.localURL || image == nil else { return }
        self.attachment = url == nil ? nil : attachment
        image = nil
        playGlyph.isHidden = true
        play()
        guard let url, let attachment else { return }
        if let hit = AttachmentThumbnails.cached(for: url) { return showStill(hit, of: attachment) }
        spinner.startAnimating()
        Task { [weak self] in
            let still = await AttachmentThumbnails.image(for: url, mediaType: attachment.mediaType)
            guard let self, self.attachment?.localURL == url else { return }
            spinner.stopAnimating()
            // An animation may have started meanwhile.
            if image == nil { showStill(still, of: attachment) }
        }
    }

    private func showStill(_ still: UIImage?, of attachment: TimelineAttachment) {
        image = still ?? UIImage(systemName: attachment.isVideo ? "video" : "photo")
        contentMode = still == nil ? .center : .scaleAspectFill
    }

    private func play() {
        playing?.cancel()
        playing = nil
        guard isOnScreen, let attachment else { return }
        playing = Task { [weak self] in
            await AnimatedImagePlayback.playInChat(attachment, resting: { self?.playGlyph.isHidden = !$0 }, show: { frame in
                self?.contentMode = .scaleAspectFill
                self?.image = frame
            })
        }
    }
}

// The dark translucent backing under white ink drawn over a photo or video: a capsule, or a circle when square.
@MainActor
final class MediaScrimView: UIView {
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        cornerConfiguration = .capsule()
        applyOpacity()
        registerForTraitChanges([UITraitAccessibilityContrast.self]) { (view: MediaScrimView, _: UITraitCollection) in view.applyOpacity() }
        NotificationCenter.default.addObserver(self, selector: #selector(applyOpacity),
                                               name: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func applyOpacity() {
        let strong = traitCollection.accessibilityContrast == .high || UIAccessibility.isReduceTransparencyEnabled
        backgroundColor = UIColor.black.withAlphaComponent(MediaOverlay.opacity(strong: strong))
    }
}

// A video's play glyph: a mark only, since a tap anywhere on the video opens it.
@MainActor
final class MediaPlayGlyph: UIView {
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        let circle = MediaScrimView()
        addSubview(circle)
        let glyph = UIImageView(image: UIImage(systemName: "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)))
        glyph.translatesAutoresizingMaskIntoConstraints = false
        glyph.tintColor = .white
        addSubview(glyph)
        let side = MediaOverlay.playDiameter
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: side), heightAnchor.constraint(equalToConstant: side),
            circle.leadingAnchor.constraint(equalTo: leadingAnchor), circle.trailingAnchor.constraint(equalTo: trailingAnchor),
            circle.topAnchor.constraint(equalTo: topAnchor), circle.bottomAnchor.constraint(equalTo: bottomAnchor),
            // The triangle's visual centre sits right of its bounds' centre.
            glyph.centerXAnchor.constraint(equalTo: centerXAnchor, constant: 2), glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// How much of a file has uploaded: over a photo or video, white on the scrim; in a file card, in the card's ink.
@MainActor
final class MediaUploadRing: UIView {
    private let track = CAShapeLayer()
    private let bar = CAShapeLayer()
    private let inset: CGFloat

    var ink: UIColor = .white { didSet { paint() } }

    var fraction: Double = 0 {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(UIAccessibility.isReduceMotionEnabled || fraction < oldValue)
            bar.strokeEnd = fraction
            CATransaction.commit()
        }
    }

    init(diameter: CGFloat = 44, onScrim: Bool = true) {
        inset = onScrim ? 9 : 2
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        if onScrim {
            let circle = MediaScrimView()
            addSubview(circle)
            NSLayoutConstraint.activate([
                circle.leadingAnchor.constraint(equalTo: leadingAnchor), circle.trailingAnchor.constraint(equalTo: trailingAnchor),
                circle.topAnchor.constraint(equalTo: topAnchor), circle.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        for shape in [track, bar] {
            shape.fillColor = nil
            shape.lineWidth = 3
            shape.lineCap = .round
            layer.addSublayer(shape)
        }
        paint()
        bar.strokeEnd = 0
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: diameter), heightAnchor.constraint(equalToConstant: diameter)])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func paint() {
        track.strokeColor = ink.withAlphaComponent(0.3).cgColor
        bar.strokeColor = ink.cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let path = UIBezierPath(arcCenter: CGPoint(x: bounds.midX, y: bounds.midY), radius: bounds.width / 2 - inset,
                                startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: true).cgPath
        track.path = path
        bar.path = path
    }
}

// A file card's icon. While the file uploads, a ring in the icon's colour takes its place.
@MainActor
final class FileIconView: UIView {
    private let glyph = UIImageView(image: UIImage(systemName: "doc.fill"))
    private let ring = MediaUploadRing(diameter: 28, onScrim: false)

    var upload: Double? {
        didSet {
            ring.isHidden = upload == nil
            glyph.alpha = upload == nil ? 1 : 0
            if let upload { ring.fraction = upload }
        }
    }

    init() {
        super.init(frame: .zero)
        glyph.translatesAutoresizingMaskIntoConstraints = false
        glyph.contentMode = .scaleAspectFit
        glyph.preferredSymbolConfiguration = .init(pointSize: 26, weight: .regular)
        ring.isHidden = true
        addSubview(glyph)
        addSubview(ring)
        NSLayoutConstraint.activate([
            glyph.leadingAnchor.constraint(equalTo: leadingAnchor), glyph.trailingAnchor.constraint(equalTo: trailingAnchor),
            glyph.topAnchor.constraint(equalTo: topAnchor), glyph.bottomAnchor.constraint(equalTo: bottomAnchor),
            ring.centerXAnchor.constraint(equalTo: centerXAnchor), ring.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        ring.ink = tintColor
    }
}

// A video's length over its bottom-leading corner, set in the footer's type so the two share a line.
@MainActor
final class MediaDurationBadge: UIView {
    private let label = UILabel()

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        let scrim = MediaScrimView()
        addSubview(scrim)
        let glyph = UIImageView(image: UIImage(systemName: "video.fill"))
        glyph.preferredSymbolConfiguration = .init(textStyle: .caption2, scale: .small)
        glyph.tintColor = .white
        glyph.contentMode = .scaleAspectFit
        label.font = .preferredFont(forTextStyle: .caption2)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .white
        let stack = UIStackView(arrangedSubviews: [glyph, label])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.alignment = .center
        stack.spacing = 4
        addSubview(stack)
        let padding = MediaOverlay.padding
        NSLayoutConstraint.activate([
            scrim.leadingAnchor.constraint(equalTo: leadingAnchor), scrim.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrim.topAnchor.constraint(equalTo: topAnchor), scrim.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding.width),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding.width),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: padding.height),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padding.height),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var text: String? {
        get { label.text }
        set { label.text = newValue }
    }
}
