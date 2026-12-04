import Foundation
import MessageStore
import Testing
@testable import MessagingCore

struct AttachmentCleanupTests {
    private let account = "alice@localhost", peer = "bob@localhost"

    @Test func onlyFilesNoMessageStillUsesGo() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cleanup-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MessageStore(url: directory.appending(path: "messages.sqlite"))
        let files = AttachmentFiles(directory: directory, account: account)
        try await store.upsertChat(accountID: account, chatID: peer, title: peer)

        let shared = file("a"), alone = file("b"), queued = file("c", state: .pending), uploaded = file("d", state: .uploaded)
        for (id, attachment) in [("first", shared), ("again", shared), ("alone", alone), ("queued", queued), ("uploaded", uploaded)] {
            try await store.insertMessage(StoredMessage(id: id, accountID: account, chatID: peer, senderID: account, body: "", isOutgoing: true,
                                                        wireID: id, attachment: attachment))
            try files.write(Data("picture".utf8), to: files.cacheURL(attachment, messageID: id))
        }
        let unclaimed = files.cacheURL(file("e"), messageID: "unclaimed")
        try files.write(Data("picture".utf8), to: unclaimed)
        for id in ["queued", "uploaded", "unclaimed"] { try files.write(Data("sealed".utf8), to: files.stagingURL(messageID: id)) }
        func names() throws -> Set<String> {
            Set(try ["cache", "staging"].flatMap { try FileManager.default.contentsOfDirectory(atPath: files.root.appending(path: $0).path) })
        }
        let now = Date()

        // Someone else's retraction unsends nothing.
        try await unsend("again", by: peer, in: store)
        try await unsend("first", by: account, in: store)
        try await unsend("alone", by: account, in: store)
        #expect(try await store.newRetractions(accountID: account, after: 0).found)
        try await files.removeUnused(account: account, store: store, now: now)
        #expect(try names() == ["a.jpg", "c.jpg", "d.jpg", "e.jpg", "queued.enc", "unclaimed.enc"])

        try await unsend("again", by: account, in: store)
        try await files.removeUnused(account: account, store: store, now: now.addingTimeInterval(AttachmentFiles.unclaimedLifetime + 60))
        #expect(try names() == ["c.jpg", "d.jpg", "queued.enc"])
        try await store.close()
    }

    private func file(_ hash: String, state: StoredAttachment.UploadState? = nil) -> StoredAttachment {
        StoredAttachment(name: "photo.jpg", mediaType: "image/jpeg", size: 7, hash: hash, secret: Data([1]), uploadState: state)
    }

    private func unsend(_ id: String, by actor: String, in store: MessageStore) async throws {
        try await store.recordEvent(accountID: account, event: MessageEvent(id: "unsend-\(id)-\(actor)", chatID: peer, actorID: actor, targetWireID: id,
                                                                            kind: .retraction, payload: "{}", updatedAt: Date(timeIntervalSince1970: 1)))
    }
}
