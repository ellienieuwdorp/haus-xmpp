import Foundation
import MessagingCore
import UIKit

// What the intake reads and reports through: the app model, or a stand-in in tests.
@MainActor protocol ComposerIntakeHost: AnyObject {
    var accountID: String { get }
    var attachmentLimit: Int { get }
}

extension AppModel: ComposerIntakeHost {}

// Makes the files that were approved, in order, and hands them to the tray, from where Send takes them. One that is too
// long or unreadable stops it before anything is sent; what was made by then is kept for the next try.
@MainActor final class ComposerIntake {
    private var made: [UUID: PickedMedia] = [:]

    func fill(_ state: ComposerState, with items: [MediaApprovalItem], host: any ComposerIntakeHost) async -> MediaApprovalOutcome {
        let account = host.accountID
        var tray: [PendingAttachment] = []
        for item in items {
            do {
                var item = item
                if let ready = made[item.id] { item.ready = ready }
                let picked = try await item.prepare(limit: host.attachmentLimit)
                made[item.id] = picked
                let preview = await AttachmentThumbnails.preview(of: picked.prepared)
                guard !Task.isCancelled, host.accountID == account else { return .cancelled }
                tray.append(PendingAttachment(id: item.id, picked: picked, preview: preview, assetIdentifier: item.assetIdentifier))
            } catch {
                guard !Task.isCancelled, host.accountID == account else { return .cancelled }
                if case AttachmentPreparer.Failure.tooLong(let seconds) = error { return .tooLong(item: item.id, seconds: seconds) }
                return .refused((error as? any LocalizedError)?.errorDescription ?? "This file could not be attached.")
            }
        }
        state.tray = tray
        return .done
    }
}
