import AppKit

// Laid out from the trailing edge, so a star appears leading the time and moves nothing. Below text the bubble keeps
// the star's slot, so starring never widens it; over a captionless photo or video the ink is white on a scrim that
// hugs it and grows leftward for a star.
final class MacFooterView: MacTimelineDrawnView {
    struct Content: Equatable {
        var isOutgoing = false
        var accent: AccentTheme = .indigo
        var isStarred = false
        var text: String?
        var glyph: MessageStatusGlyph?
        var overMedia = false
    }

    var content = Content() { didSet { if content != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayOptionsChanged),
                                                          name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func displayOptionsChanged() { if content.overMedia { needsDisplay = true } }

    struct Placement: Equatable {
        var glyph: CGRect?
        var text: CGRect?
        var star: CGRect?
        var scrim: CGRect?
    }

    // Laid out from the trailing edge: the receipt's slot, the time, then the star, so the star appears without moving
    // the rest. Over media the ink sits inside the scrim's padding and the scrim starts at the leading ink.
    static func placement(_ content: Content, in bounds: CGRect, metrics: MacTimelineMetrics) -> Placement {
        var placement = Placement()
        let padding = content.overMedia ? MediaOverlay.padding : .zero
        let line = CGRect(x: padding.width, y: padding.height, width: bounds.width - 2 * padding.width, height: bounds.height - 2 * padding.height)
        let slot = MacTimelineMetrics.statusSlot
        var x = line.maxX
        var inkStart: CGFloat?
        if let glyph = content.glyph {
            x -= slot.width
            let width = MessageStatusArt.designWidth(glyph) * MacTimelineMetrics.statusScale
            placement.glyph = CGRect(x: x + slot.width - width, y: line.minY + (line.height - slot.height) / 2, width: width, height: slot.height)
            inkStart = x
            x -= 4
        }
        if let text = content.text {
            let width = MacTimelineMetrics.lineWidth(text, metrics.caption2)
            x -= width
            placement.text = CGRect(x: x, y: line.minY + (line.height - metrics.caption2Line) / 2, width: width, height: metrics.caption2Line)
            inkStart = x
            x -= 4
        }
        if content.isStarred {
            x -= metrics.starSize.width
            placement.star = CGRect(x: x, y: line.minY + (line.height - metrics.starSize.height) / 2, width: metrics.starSize.width,
                                    height: metrics.starSize.height)
            inkStart = x
        }
        if content.overMedia, let inkStart {
            placement.scrim = CGRect(x: inkStart - padding.width, y: 0, width: line.maxX - inkStart + 2 * padding.width, height: bounds.height)
        }
        return placement
    }

    override func draw(_ dirtyRect: NSRect) {
        #if DEBUG
        debugNoteDraw(dirtyRect)
        #endif
        let metrics = MacTimelineMetrics.shared
        let color: NSColor = content.overMedia ? .white : content.isOutgoing ? content.accent.bubbleText.withAlphaComponent(0.85) : .secondaryLabelColor
        let placement = Self.placement(content, in: bounds, metrics: metrics)
        if let scrim = placement.scrim {
            let workspace = NSWorkspace.shared
            let strong = workspace.accessibilityDisplayShouldReduceTransparency || workspace.accessibilityDisplayShouldIncreaseContrast
            NSColor.black.withAlphaComponent(MediaOverlay.opacity(strong: strong)).setFill()
            NSBezierPath(roundedRect: scrim, xRadius: scrim.height / 2, yRadius: scrim.height / 2).fill()
        }
        if let glyph = content.glyph, let rect = placement.glyph {
            Self.drawTinted(MessageStatusArt.image(glyph, scale: MacTimelineMetrics.statusScale), in: rect, color: color)
        }
        if let text = content.text, let rect = placement.text {
            (text as NSString).draw(at: rect.origin, withAttributes: [.font: metrics.caption2, .foregroundColor: color])
        }
        if let rect = placement.star {
            Self.drawTinted(metrics.star, in: rect, color: color)
        }
    }

    static func drawTinted(_ image: NSImage, in rect: NSRect, color: NSColor) {
        guard let context = NSGraphicsContext.current?.cgContext,
              let cgImage = image.cgImage(forProposedRect: nil, context: NSGraphicsContext.current, hints: nil) else { return }
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        let local = CGRect(origin: .zero, size: rect.size)
        context.clip(to: local, mask: cgImage)
        context.setFillColor(color.cgColor)
        context.fill(local)
        context.restoreGState()
    }
}

extension MacFooterView.Content {
    init(_ input: MacRowInput, message: TimelineMessage, accent: AccentTheme) {
        self.init(isOutgoing: input.isOutgoing, accent: accent, isStarred: message.isStarred, text: input.footer,
                  glyph: input.hasStatus ? message.statusGlyph : nil, overMedia: input.footerOverMedia)
    }
}

extension MacFooterView {
    // The bubble ends below the footer, or with a captionless photo or video, which the footer then lies over with the
    // scrim's padding round it. `bubble` gives the bubble's origin and width. Nonisolated for the queue's row layout.
    nonisolated static func frames(_ input: MacRowInput, bubble: CGRect, extras: CGRect?, footerTop: CGFloat,
                                   footerHeight: CGFloat) -> (bubble: CGRect, footer: CGRect) {
        let inset = MacTimelineMetrics.bubblePaddingH
        guard input.footerOverMedia, let extras else {
            let footer = CGRect(x: bubble.minX + inset, y: footerTop, width: bubble.width - 2 * inset, height: footerHeight)
            return (CGRect(x: bubble.minX, y: bubble.minY, width: bubble.width, height: footer.maxY + MacTimelineMetrics.bubbleBottom - bubble.minY), footer)
        }
        let padding = MediaOverlay.padding
        return (extras, CGRect(x: extras.minX + inset - padding.width, y: extras.maxY - MediaOverlay.bottomInset - footerHeight - padding.height,
                               width: extras.width - 2 * inset + 2 * padding.width, height: footerHeight + 2 * padding.height))
    }
}

extension MacRowInput {
    // A captionless photo or video reaches the bubble's bottom edge and the footer lies over it.
    var footerOverMedia: Bool { !hasText && extras?.endsWithMedia == true }
}

extension MacRowInput.Extras {
    // A photo or video is the last part, edge to edge at the bubble's bottom when no caption follows it.
    var endsWithMedia: Bool { content.attachment?.showsPreview == true && content.linkPreview == nil }

    static func footerOverMedia(_ message: TimelineMessage) -> Bool {
        !message.showsPlaceholder && message.displayedText.isEmpty && message.attachment?.showsPreview == true && message.linkPreview == nil
    }
}

extension MacTimelineMessageCell {
    // VoiceOver's label for the row, with an attached video's length once its file has been read.
    func labelElement(_ message: TimelineMessage, sender: String?) {
        element.message = message
        let video = message.attachment?.isVideo == true && !message.showsPlaceholder ? message.attachment?.localURL : nil
        let duration = video.flatMap(AttachmentThumbnails.cachedDuration(for:))
        element.setAccessibilityLabel(message.accessibilityDescription(sender: sender, videoDuration: duration))
        guard let video, let mediaType = message.attachment?.mediaType, duration == nil else { return }
        Task { [weak self] in
            let seconds = await AttachmentThumbnails.duration(for: video, mediaType: mediaType)
            guard let self, let seconds, let shown = self.message, shown.id == message.id, shown.attachment?.localURL == video else { return }
            element.setAccessibilityLabel(shown.accessibilityDescription(sender: shown.senderName(contactName: context.contactName), videoDuration: seconds))
        }
    }
}
