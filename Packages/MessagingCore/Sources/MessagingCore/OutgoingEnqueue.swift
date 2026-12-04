import CryptoKit
import Foundation
import MessageStore
import OMEMO
import UniformTypeIdentifiers
import XMPPProtocol

/// Plaintext is cached by hash per account; ciphertext waiting for a PUT is staged per message. Both live in the
/// shared container with complete-until-first-unlock protection, never inside SQLite.
public struct AttachmentFiles: Sendable {
    public let root: URL

    public init(directory: URL, account: String) {
        root = Self.root(directory: directory, account: account)
        for sub in ["cache", "staging"] {
            try? FileManager.default.createDirectory(at: root.appending(path: sub), withIntermediateDirectories: true,
                                                     attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
    }

    public static func root(directory: URL, account: String) -> URL {
        let scope = SHA256.hash(data: Data(account.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "attachments/\(scope)", directoryHint: .isDirectory)
    }

    public func cached(_ attachment: StoredAttachment, messageID: String) -> URL? {
        let url = cacheURL(attachment, messageID: messageID)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Legacy links stored by older builds have no key of their own, so the message ID keys the cache instead.
    public func cacheURL(_ attachment: StoredAttachment, messageID: String) -> URL {
        let key = attachment.hash.isEmpty ? "m-" + messageID : attachment.hash
        let ext = (attachment.name as NSString).pathExtension.lowercased()
        return root.appending(path: "cache/" + key + (ext.isEmpty ? "" : "." + ext))
    }

    public func stagingURL(messageID: String) -> URL { root.appending(path: "staging/\(messageID).enc") }

    public func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

extension StoredAttachment {
    // Common types iOS does not declare: their files have no media type of their own.
    private static let undeclaredExtensions: Set<String> = [
        "7z", "apk", "deb", "dwg", "dxf", "exe", "gpx", "iso", "kml", "kmz", "mkv", "mobi", "msi", "odp", "ods", "odt", "ovpn", "rar", "srt",
        "stl", "toml", "torrent",
    ]

    /// The extension the upload service sees: the name's own when it is a known one for the media type, else the media
    /// type's. What follows the last dot can otherwise be part of the name ("Offer for J.Smith").
    public var uploadExtension: String? {
        let type = UTType(mimeType: mediaType) ?? .data
        let own = (name as NSString).pathExtension.lowercased()
        let isKnown = UTType(filenameExtension: own, conformingTo: type)?.isDeclared == true || type == .data && Self.undeclaredExtensions.contains(own)
        return isKnown ? own : type.preferredFilenameExtension
    }
}

/// Already reduced to what we are willing to upload. `data` may be memory-mapped, so a large video is not copied
/// onto the heap before it is sealed.
public struct PreparedAttachment: Sendable {
    public let data: Data
    public let name: String
    public let mediaType: String
    public let width: Int?
    public let height: Int?

    public init(data: Data, name: String, mediaType: String, width: Int?, height: Int?) {
        self.data = data; self.name = name; self.mediaType = mediaType; self.width = width; self.height = height
    }
}

/// The composer's durable enqueue; needs no transport lease. Each message is one `enqueueOutgoing` transaction and
/// the drain seals and sends it under the lease. A file is sealed once with XEP-0454 here and its ciphertext and key
/// stored before the row, so every attempt sends the same bytes. `authorize` refuses an account that signed out meanwhile,
/// before anything is written and again in the transaction.
public enum OutgoingEnqueue {
    public static let maximumTextBytes = 16_384

    public enum Failure: Error, Equatable, Sendable { case emptyText, textTooLong, invalidRecipient, fileTooLarge }

    /// The message stays unsendable until its PUT succeeds. Never with a caption: Conversations shows a file only when
    /// the body is exactly its link, so a caption goes as its own message.
    @discardableResult
    public static func file(_ prepared: PreparedAttachment, id: String = UUID().uuidString, account: String, chatID: String,
                            reply: MessageReply? = nil, limit: Int, store: MessageStore, files: AttachmentFiles,
                            encryption: OMEMOService, authorize: @Sendable () throws -> Void = {}) async throws -> StoredMessage {
        try authorize()
        guard prepared.data.count <= min(limit, AttachmentTransfer.maximumBytes) else { throw Failure.fileTooLarge }
        let sealed = try AttachmentTransfer.seal(prepared.data)
        let attachment = StoredAttachment(name: prepared.name, mediaType: prepared.mediaType, size: prepared.data.count,
                                          width: prepared.width, height: prepared.height, hash: Data.sha256(prepared.data).hexString,
                                          cipherHash: Data.sha256(sealed.ciphertext).hexString,
                                          secret: try encryption.sealAttachmentSecret(account: account, key: sealed.key, iv: sealed.iv),
                                          uploadState: .pending)
        let staged = files.stagingURL(messageID: id), cache = files.cacheURL(attachment, messageID: id)
        // Another message may already show the same file.
        let written = FileManager.default.fileExists(atPath: cache.path) ? [staged] : [staged, cache]
        try files.write(sealed.ciphertext, to: staged)
        try files.write(prepared.data, to: cache)
        let message = StoredMessage(id: id, accountID: account, chatID: chatID, senderID: account, body: "", isOutgoing: true,
                                    reply: reply, encryptionProfile: "pending", attachment: attachment)
        do { try await store.enqueueOutgoing(message, authorize: authorize) } catch {
            // A file left behind belongs to no message; the caller needs the enqueue's error.
            for file in written { try? FileManager.default.removeItem(at: file) }
            throw error
        }
        // `removeUnused` may have taken the file for an unsent message's until now. The message is stored either way.
        if files.cached(attachment, messageID: id) == nil { try? files.write(prepared.data, to: cache) }
        return message
    }

    /// `linkPreview` is frozen, so every retry seals the same bytes.
    @discardableResult
    public static func text(_ body: String, id: String = UUID().uuidString, account: String, chatID: String,
                            reply: MessageReply? = nil, linkPreview: StoredLinkPreview? = nil, store: MessageStore,
                            authorize: @Sendable () throws -> Void = {}) async throws -> StoredMessage {
        let message = try textMessage(body, id: id, account: account, chatID: chatID, reply: reply, linkPreview: linkPreview)
        try await store.enqueueOutgoing(message, authorize: authorize)
        return message
    }

    /// Validated against what the wire accepts, so a refused body is never stored.
    public static func textMessage(_ body: String, id: String, account: String, chatID: String, reply: MessageReply? = nil,
                                   linkPreview: StoredLinkPreview? = nil) throws -> StoredMessage {
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.emptyText }
        guard body.utf8.count <= maximumTextBytes else { throw Failure.textTooLong }
        let wireReply = reply.map { XMPPReply(id: $0.wireID, to: $0.senderID, body: $0.body) }
        guard XMPPClient.messageProblem(to: chatID, body: body, id: id, reply: wireReply) == nil else { throw Failure.invalidRecipient }
        return StoredMessage(id: id, accountID: account, chatID: chatID, senderID: account, body: body, isOutgoing: true,
                             reply: reply, encryptionProfile: "pending", linkPreview: linkPreview)
    }
}
