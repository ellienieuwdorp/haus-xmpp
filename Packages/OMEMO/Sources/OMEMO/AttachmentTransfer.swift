import CryptoKit
import Foundation
import MessageStore
import OMEMOCrypto
import XMPPProtocol

/// Turns downloaded XEP-0454 ciphertext back into a file only when the GCM tag authenticates and both
/// hashes match what the authenticated message promised.
public enum AttachmentTransfer {
    public enum Failure: Error, Equatable { case cipherHashMismatch, authenticationFailed, plainHashMismatch, tooLarge, unencrypted }
    public static let maximumBytes = 32 * 1024 * 1024

    /// The largest plaintext to seal for a service whose `max-file-size` is `serverMaximum`: that limit applies
    /// to the uploaded ciphertext, which carries the GCM tag.
    public static func plaintextLimit(serverMaximum: Int?) -> Int {
        guard let serverMaximum else { return maximumBytes }
        return max(0, min(maximumBytes, serverMaximum - AttachmentCrypto.tagByteCount))
    }

    public static func open(_ downloaded: Data, key: Data, iv: Data, expectedCipherHash: Data?, expectedPlainHash: Data?) throws -> Data {
        guard downloaded.count <= maximumBytes + AttachmentCrypto.tagByteCount else { throw Failure.tooLarge }
        if let expectedCipherHash, Data.sha256(downloaded) != expectedCipherHash { throw Failure.cipherHashMismatch }
        let plaintext: Data
        do { plaintext = try AttachmentCrypto.open(EncryptedAttachment(ciphertext: downloaded, key: key, iv: iv), maximumBytes: maximumBytes) }
        catch { throw Failure.authenticationFailed }
        if let expectedPlainHash, !expectedPlainHash.isEmpty, Data.sha256(plaintext) != expectedPlainHash { throw Failure.plainHashMismatch }
        return plaintext
    }

    /// Generates key and IV once; the caller stores them before the first PUT.
    public static func seal(_ plaintext: Data) throws -> (ciphertext: Data, key: Data, iv: Data) {
        let sealed = try AttachmentCrypto.seal(plaintext, maximumBytes: maximumBytes)
        return (sealed.ciphertext, sealed.key, sealed.iv)
    }
}

extension OMEMOService {
    /// Seals key and IV at rest, bound to the account like the ratchet state. No key material (an unencrypted
    /// source) seals to a non-empty marker.
    public nonisolated func sealAttachmentSecret(account: String, key: Data?, iv: Data?) throws -> Data {
        guard (key == nil) == (iv == nil), key.map({ $0.count == 32 }) ?? true, iv.map({ $0.count == 12 }) ?? true else { throw OMEMOError.invalidContent }
        return try protection.seal((iv ?? Data()) + (key ?? Data()), account: account)
    }

    /// Nil means the file was shared without encryption; callers may still download it. `sealedAs` is the stored
    /// attachment's `sealedAccount`.
    public nonisolated func openAttachmentSecret(account: String, secret: Data, sealedAs: String? = nil) throws -> (key: Data, iv: Data)? {
        let material = try protection.open(secret, account: account, sealedAs: sealedAs)
        if material.isEmpty { return nil }
        guard material.count == 44 else { throw OMEMOError.invalidContent }
        return (Data(material.suffix(32)), Data(material.prefix(12)))
    }

    nonisolated func fileSharing(for attachment: StoredAttachment, account: String) throws -> MessageContent.FileSharing {
        guard attachment.uploadState == .uploaded, let url = attachment.url, let hash = Data(hex: attachment.hash), hash.count == 32 else { throw OMEMOError.unavailable }
        // A message never shares a file that was uploaded unencrypted.
        guard let secret = try openAttachmentSecret(account: account, secret: attachment.secret, sealedAs: attachment.sealedAccount)
        else { throw OMEMOError.invalidContent }
        return MessageContent.FileSharing(name: attachment.name, mediaType: attachment.mediaType, size: attachment.size, width: attachment.width, height: attachment.height,
                                          hash: hash, url: url, key: secret.key, iv: secret.iv, cipherHash: attachment.cipherHash.flatMap { Data(hex: $0) })
    }

    nonisolated func storedAttachment(_ file: MessageContent.FileSharing, account: String) throws -> StoredAttachment {
        // The whole link with its key, so a link that only shares the address never shows another message's file.
        let link = Data((file.url + "#").utf8) + (file.iv ?? Data()) + (file.key ?? Data())
        return StoredAttachment(name: file.name, mediaType: file.mediaType, size: file.size, width: file.width, height: file.height,
                                hash: file.hash.isEmpty ? "l-" + Data.sha256(link).hexString.prefix(62) : file.hash.hexString,
                                cipherHash: file.cipherHash?.hexString,
                                secret: try sealAttachmentSecret(account: account, key: file.key, iv: file.iv), url: file.url)
    }
}
