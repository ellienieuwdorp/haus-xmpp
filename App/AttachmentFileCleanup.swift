import Foundation
import MessageStore
import MessagingCore
import OSLog

// Looks at every file once per account and launch, and again after any process recorded a retraction.
@MainActor final class AttachmentFileCleanup {
    private var account = ""
    private var cursor = 0
    private var running = false
    private var again = false

    func run(account: String, store: MessageStore, files: AttachmentFiles, everything: Bool = false) async {
        if everything { self.account = "" }
        again = true
        guard !running else { return }
        running = true
        defer { running = false }
        while again {
            again = false
            await pass(account: account, store: store, files: files)
        }
    }

    private func pass(account: String, store: MessageStore, files: AttachmentFiles) async {
        let isFirst = self.account != account
        self.account = account
        do {
            let retractions = try await store.newRetractions(accountID: account, after: isFirst ? 0 : cursor)
            cursor = retractions.cursor
            if isFirst || retractions.found { try await files.removeUnused(account: account, store: store, now: Date()) }
        } catch MessageStoreError.suspended {
            // The front reloads the chat list, which runs this again.
            self.account = ""
        } catch {
            Logger(subsystem: "haus.xmpp.ios", category: "attachments").error("file cleanup failed: \((error as NSError).code, privacy: .public)")
        }
    }
}

extension AppModel {
    var files: AttachmentFiles? { storageDirectory.map { AttachmentFiles(directory: $0, account: accountID) } }

    func removeUnsentFiles() {
        guard let store, let files, !accountID.isEmpty else { return }
        let account = accountID, cleanup = fileCleanup
        // A message unsent during its download: the file lands after the cleanup that would have removed it.
        downloads.onSaved = { job in
            guard job.account == account, let message = try? await store.message(accountID: account, messageID: job.messageID),
                  let events = try? await store.events(accountID: account, chatID: message.chatID, messageID: message.id),
                  message.applying(events).isRetracted else { return }
            await cleanup.run(account: account, store: store, files: files, everything: true)
        }
        Task { await cleanup.run(account: account, store: store, files: files) }
    }

    // The staged files stay, so they go out after signing in again.
    func stopUploads(of account: String) {
        guard let store, let uploader, !account.isEmpty else { return }
        let settler = UploadSettler(store: store, tasks: uploader, journal: uploader.journal)
        Task { await BackgroundActivity.during("Stop uploads") { await settler.stop(account: account) } }
    }
}
