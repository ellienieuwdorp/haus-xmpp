import Foundation
import ImageIO
import MessageStore
import XMPPProtocol

// Built from stored data only, so its layout is known before the first layout and never changes on screen.
struct TimelineLinkPreview: Sendable, Equatable {
    enum Variant: Sendable, Equatable {
        case large
        case small
        case text
    }

    enum Image: Sendable, Equatable {
        case data(Data)
        case file(URL)

        // For caches of decoded images. The data's digest: a correction can replace an image under the same message ID.
        var cacheKey: String {
            switch self {
            case .data(let data): "data:" + LinkScan.digest(of: data)
            case .file(let url): "file:" + url.path
            }
        }

        // An image whose header declares more than `LinkScan.imagePixelBudget` is never decoded.
        func thumbnail(maxPixelSize: Int) -> CGImage? {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            let source: CGImageSource? = switch self {
            case .data(let data): CGImageSourceCreateWithData(data as CFData, options)
            case .file(let url): CGImageSourceCreateWithURL(url as CFURL, options)
            }
            return source.flatMap { LinkScan.thumbnail(of: $0, maxPixelSize: maxPixelSize) }
        }
    }

    // The link in the body, never a URL from page metadata.
    let url: URL
    let host: String
    let title: String?
    let summary: String?
    var image: Image? = nil
    var imageAlt: String? = nil
    let variant: Variant
    var imageAspectRatio: Double? = nil

    static func variant(imageWidth: Int?, imageHeight: Int?) -> Variant {
        guard let width = imageWidth, let height = imageHeight, width > 0, height > 0 else { return .text }
        let aspect = Double(width) / Double(height)
        return width >= 300 && aspect >= 1 && aspect <= 2.2 ? .large : .small
    }

    var accessibilityDescription: String {
        "Link preview: " + [title, host].compactMap { $0 }.joined(separator: ", ")
    }
}

struct FetchedLinkPreview: Sendable, Equatable {
    let title: String?
    let summary: String?
    var imageAlt: String? = nil
    var imageFile: URL? = nil
    var imageWidth: Int? = nil
    var imageHeight: Int? = nil
}

extension StoredMessage {
    func previewableLinks(uploadHosts: Set<String>) -> [URL] {
        guard attachment == nil, !isRetracted, unreadableReason == nil else { return [] }
        return LinkScan.previewableURLs(in: body, uploadHosts: uploadHosts)
    }

    func linkPreviewCandidate(uploadHosts: Set<String>) -> URL? { previewableLinks(uploadHosts: uploadHosts).first }
}

// The rules the timeline and the chat's list of links share. They read the message given, which can be older than the
// loaded timeline window.
extension ConversationSource {
    // The preview the message carried for this link, else our own fetch. Our cache never shows on our own messages (the
    // peer got only what they carried), a non-contact's, or with the setting off, even when another message fetched it.
    func linkPreview(for url: URL, in message: StoredMessage) -> TimelineLinkPreview? {
        guard message.accountID == accountID, let host = LinkDetection.displayHost(for: url) else { return nil }
        if let carried = message.linkPreview, carried.url == url.absoluteString { return TimelineLinkPreview(carried, url: url, host: host) }
        guard let fetched = linkPreviews[LinkDetection.cacheKey(for: url)], mayFetchLinkPreview(for: message),
              message.previewableLinks(uploadHosts: linkPreviewUploadHosts).contains(url) else { return nil }
        return TimelineLinkPreview(fetched, url: url, host: host)
    }

    // Only ever the message's first link, and none while a link in the body has a preview that came with the message.
    func linkPreviewToFetch(for message: StoredMessage) -> URL? {
        let links = message.previewableLinks(uploadHosts: linkPreviewUploadHosts)
        guard message.accountID == accountID, let first = links.first, LinkDetection.isFetchable(first),
              !links.contains(where: { $0.absoluteString == message.linkPreview?.url }), mayFetchLinkPreview(for: message) else { return nil }
        return first
    }
}

extension TimelineLinkPreview {
    // Nil with neither a title nor a readable image: nothing to draw.
    fileprivate init?(_ carried: StoredLinkPreview, url: URL, host: String) {
        let size = carried.imageData.flatMap { LinkScan.pixelSize(of: $0) }
        guard carried.title != nil || size != nil else { return nil }
        self.init(url: url, host: host, title: carried.title, summary: carried.summary,
                  image: size == nil ? nil : carried.imageData.map(Image.data), imageAlt: carried.imageAlt,
                  variant: Self.variant(imageWidth: size?.width, imageHeight: size?.height),
                  imageAspectRatio: size.map { Double($0.width) / Double($0.height) })
    }

    fileprivate init?(_ fetched: FetchedLinkPreview, url: URL, host: String) {
        guard fetched.title != nil || fetched.imageFile != nil else { return nil }
        let size = fetched.imageFile == nil ? nil : fetched.imageWidth.flatMap { width in fetched.imageHeight.map { (width, $0) } }
        let variant = Self.variant(imageWidth: size?.0, imageHeight: size?.1)
        self.init(url: url, host: host, title: fetched.title, summary: fetched.summary,
                  image: variant == .text ? nil : fetched.imageFile.map(Image.file), imageAlt: fetched.imageAlt,
                  variant: variant, imageAspectRatio: variant == .text ? nil : size.map { Double($0.0) / Double($0.1) })
    }
}
