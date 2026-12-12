import Foundation
import MessagingCore
import UIKit

// Nothing of an item is read until its page or its thumbnail shows, so a list of them costs next to nothing.
struct MediaApprovalItem: Identifiable {
    enum Original {
        case picked(PickedOriginal)
        case prepared(PreparedAttachment)
    }

    let id: UUID
    let original: Original
    var edit: MediaEdit?
    var ready: PickedMedia?
    var assetIdentifier: String?
    var placeholder: UIImage?

    init(id: UUID = UUID(), _ original: Original, edit: MediaEdit? = nil) {
        self.id = id; self.original = original; self.edit = edit
    }

    func prepare(limit: Int) async throws -> PickedMedia {
        if let ready, ready.edit == edit { return ready }
        switch original {
        case .prepared(let prepared): return PickedMedia(prepared)
        case .picked(let picked):
            return try await AttachmentStage.$item.withValue(id) {
                AttachmentStage.checking()
                let source = try await picked.get()
                let prepared = try await AttachmentPreparer.prepare(source, edit: edit, limit: limit)
                return PickedMedia(prepared, source: prepared.isAnimation || source.kind == .file || source.sendsAsFile ? nil : source, edit: edit)
            }
        }
    }

    // What an accepted offer to shorten does: the start of a video's selection, or an animation's first frame as a photo.
    mutating func shorten(to seconds: Int) {
        edit = seconds == AttachmentPreparer.firstFrame ? .image(ImageEdit()) : .video((edit?.trim ?? .first(seconds)).keepingFirst(seconds))
    }
}

struct MediaApprovalRequest {
    var items: [MediaApprovalItem]
    var caption = ""
    var recipients: [String] = []
    var captionPlaceholder = "Add a caption…"
    // The largest file the account can send.
    var limit: Int
    // The last page when nil.
    var focus: UUID?
    var notice: String?
    // The way out is Back, to the screen before it.
    var returns = false
    var showsProgress = true
}

enum MediaApprovalOutcome: Equatable {
    case done
    case tooLong(item: UUID, seconds: Int)
    case refused(String)
    case cancelled
}

@MainActor struct MediaApprovalActions {
    var send: (_ items: [MediaApprovalItem], _ caption: String) async -> MediaApprovalOutcome
    var cancel: (_ caption: String) -> Void
    var captionChanged: (String) -> Void = { _ in }
    var itemsChanged: ([MediaApprovalItem]) -> Void = { _ in }
    // Nil hides the button. Returns the items in their new order, or nil when nothing was picked.
    var addMore: ((_ items: [MediaApprovalItem]) async -> [MediaApprovalItem]?)?
}
