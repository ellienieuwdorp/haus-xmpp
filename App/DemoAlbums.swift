#if DEBUG
import Foundation
import MessageStore
import MessagingCore
import XMPPProtocol

extension DemoSamples {
    // `-demo-albums` ends Alex's chat with three albums: five files with a caption, two of our own, and three.
    static func albumMessages(files: AttachmentFiles?, morning: Date) async throws -> [StoredMessage] {
        guard ProcessInfo.processInfo.arguments.contains("-demo-albums"), let files, let lake = DemoArt.lakePhotoJPEG(),
              let pier = DemoMedia.pierPhotoJPEG(), let cafe = DemoArt.cafeThumbnailJPEG() else { return [] }
        let clip = await DemoMedia.clipMP4(.ferry, width: 640, height: 360, seconds: 4) ?? Data()
        var sent = morning.addingTimeInterval(120)
        func next(_ id: String, outgoing: Bool, _ body: String = "", _ data: Data? = nil) throws -> StoredMessage {
            sent += 5
            let isClip = data == clip
            let file = data.map {
                StoredAttachment(name: id + (isClip ? ".mp4" : ".jpg"), mediaType: isClip ? "video/mp4" : "image/jpeg", size: $0.count, width: 1200,
                                 height: 900, hash: Data.sha256($0).hexString, secret: Data([0]), url: outgoing ? "https://upload.example.org/" + id : nil,
                                 uploadState: outgoing ? .uploaded : nil)
            }
            if let data, let file { try files.write(data, to: files.cacheURL(file, messageID: id)) }
            return StoredMessage(id: id, accountID: account, chatID: alex, senderID: outgoing ? account : alex, body: body, sentAt: sent,
                                 isOutgoing: outgoing, wireID: id, attachment: file)
        }
        var messages: [StoredMessage] = []
        for (index, data) in [lake, pier, clip, cafe, lake].enumerated() { messages.append(try next("sample-album-trip-\(index)", outgoing: false, "", data)) }
        messages.append(try next("sample-album-caption", outgoing: false, "Everything from the lake, the ferry included"))
        for (index, data) in [pier, lake].enumerated() { messages.append(try next("sample-album-own-\(index)", outgoing: true, "", data)) }
        for (index, data) in [cafe, pier, clip].enumerated() { messages.append(try next("sample-album-last-\(index)", outgoing: false, "", data)) }
        return messages
    }

    static func writeAlbumReactions(to store: MessageStore, morning: Date) async throws {
        guard ProcessInfo.processInfo.arguments.contains("-demo-albums") else { return }
        for (target, emoji) in [("sample-album-last-1", "❤️"), ("sample-album-own-0", "😂")] {
            let reaction = AuthenticatedReaction(id: target + "-reaction", chatID: alex, actorID: alex, targetWireID: target, reactions: [emoji],
                                                 updatedAt: morning.addingTimeInterval(300))
            try await store.recordReaction(accountID: account, reaction: reaction)
        }
    }
}
#endif
