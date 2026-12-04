import Foundation
import MessagingCore

// What a prepared pick brings to the tray: its file and, for a photo or video, the original it came from.
struct PickedMedia: Sendable {
    let prepared: PreparedAttachment
    var source: MediaSource?
    // Set when the first preparation already carried one, such as an accepted "Send first m:ss".
    var edit: MediaEdit?

    init(_ prepared: PreparedAttachment, source: MediaSource? = nil, edit: MediaEdit? = nil) {
        self.prepared = prepared; self.source = source; self.edit = edit
    }
}

// What a tray item keeps to be edited again. The file it had before any edit stays, so Revert needs no new encode.
struct EditableMedia {
    let source: MediaSource
    let baseline: MediaEdit?
    var edit: MediaEdit?
    let original: PreparedAttachment
    let originalPreview: PlatformImage?

    init?(_ picked: PickedMedia, preview: PlatformImage?) {
        guard let source = picked.source else { return nil }
        self.source = source
        baseline = picked.edit
        edit = picked.edit
        original = picked.prepared
        originalPreview = preview
    }

    var isEdited: Bool { edit != baseline }
}

// Loads a pick's original once, so a start offered after a too-long first try comes from the same file.
actor PickedOriginal {
    private var load: (@Sendable () async throws -> MediaSource)?
    private var source: MediaSource?

    init(_ load: @escaping @Sendable () async throws -> MediaSource) { self.load = load }
    init(_ source: MediaSource) { self.source = source }

    func get() async throws -> MediaSource {
        if let source { return source }
        guard let load else { throw AttachmentPreparer.Failure.unreadable }
        let made = try await load()
        source = made
        self.load = nil
        return made
    }

    // The first `seconds` when a too-long first try offered them. An animation drops its source: an edit would freeze it.
    func prepare(keepingFirst seconds: Int?, limit: Int) async throws -> PickedMedia {
        let source = try await get()
        let still = seconds == AttachmentPreparer.firstFrame
        let edit = still ? nil : seconds.map { MediaEdit.video(.first($0)) }
        let prepared = try await AttachmentPreparer.prepare(source, edit: edit, limit: limit, still: still)
        return PickedMedia(prepared, source: prepared.isAnimation ? nil : source, edit: edit)
    }
}
