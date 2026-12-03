import Foundation
import MessageStore
import MessagingCore

extension AppModel: ChatLibrarySource, ChatLibraryCountSource {
    func chatLibraryPage(accountID account: String, chatID: String, kind: ChatLibraryKind, window: ChatLibraryWindow,
                         limit: Int) async throws -> ChatLibraryPage {
        guard let store, account == accountID else { throw CancellationError() }
        return try await store.chatLibrary(accountID: account, chatID: chatID, kind: kind, window: window, limit: limit)
    }

    func chatMediaLibrary(chatID: String, kind: ChatLibraryKind) -> ChatMediaLibrary {
        let library = ChatMediaLibrary(source: self, accountID: accountID, chatID: chatID, kind: kind)
        chatLibraries.add(library)
        return library
    }

    func chatLibraryCount(accountID account: String, chatID: String) async throws -> Int {
        guard let store, account == accountID else { throw CancellationError() }
        return try await store.chatLibraryCount(accountID: account, chatID: chatID)
    }

    // Shows how much the chat's library holds, again whenever the chat changes, until the caller's task is cancelled.
    func followChatLibraryCount(of chatID: String, show: (ChatLibraryCount) -> Void) async {
        let account = accountID
        await ChatLibraryCounter(source: self, accountID: account, chatID: chatID, clock: ContinuousClock())
            .follow(chatLibraries.changes(of: chatID, account: account), show: show)
    }

    func attachmentDisplayed(_ messageID: String) {
        guard let files else { return }
        downloads.displayed(messageID, attachment: messages.first { $0.id == messageID }?.attachment, files: files)
    }

    func downloadAttachment(_ messageID: String) {
        guard let files, let message = messages.first(where: { $0.id == messageID }) else { return }
        downloads.request(message, files: files, account: accountID)
    }

    // The decrypted copy in the account's file cache, where the timeline reads it too; nil until it is downloaded.
    func localFile(for item: ChatLibraryItem) -> URL? {
        guard item.message.accountID == accountID, let attachment = item.attachment else { return nil }
        return attachmentFiles[item.id] ?? files?.cached(attachment, messageID: item.id)
    }

    // The timeline's download policy; a chat is known as `loadAttachments` decides, or once the timeline shows we wrote.
    func libraryItemsShown(_ items: [ChatLibraryItem], in chatID: String) {
        guard let files else { return }
        let own = items.filter { $0.message.accountID == accountID && $0.message.chatID == chatID }
        guard !own.isEmpty else { return }
        let known = isGroup(chatID) || chats.first { $0.id == chatID }?.isPinned == true || messages.contains { $0.chatID == chatID && $0.isOutgoing }
        downloads.load(own.map(\.message), known: known, blocked: blocklist, files: files, account: accountID, onDisk: { attachmentFiles[$0] != nil })
        for item in own { downloads.displayed(item.id, attachment: item.attachment, files: files) }
    }

    // A tap on an item, also outside the loaded timeline window; the file arrives in `attachmentFiles`.
    func downloadAttachment(of item: ChatLibraryItem) {
        guard item.message.accountID == accountID, let files, let attachment = item.attachment, attachmentFiles[item.id] == nil else { return }
        if let cached = files.cached(attachment, messageID: item.id) {
            downloads.onFile(accountID, [item.id], cached)
        } else if attachment.url != nil, attachment.uploadState == nil {
            downloads.request(item.message, files: files, account: accountID, unseen: true)
        }
    }
}
