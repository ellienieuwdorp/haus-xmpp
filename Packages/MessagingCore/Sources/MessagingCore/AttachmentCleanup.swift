import Foundation
import MessageStore

extension AttachmentFiles {
    // A composer or share extension writes its files before the message that names them is stored.
    static let unclaimedLifetime: TimeInterval = 24 * 60 * 60

    /// Deletes the plaintext only unsent messages used, ciphertext that is uploaded, and old files no message names.
    /// Ciphertext still waiting for its upload stays. Calls must not overlap; the next one finishes what one left.
    public func removeUnused(account: String, store: MessageStore, now: Date) async throws {
        let uses = try await store.attachmentUses(accountID: account)
        let wanted = cacheNames(uses, unsent: false), unsent = cacheNames(uses, unsent: true)
        try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var work = FileWork()
        for file in try contents(cache) where !wanted.contains(file.lastPathComponent) {
            if unsent.contains(file.lastPathComponent) {
                work.run { try move(file, over: aside) }
            } else {
                work.run { try removeUnclaimed(file, now: now) }
            }
        }
        let moved = try contents(aside)
        // The same photo may have been sent again since its file was moved. A message stored after this look writes its
        // file again.
        let wantedNow = moved.isEmpty ? [] : cacheNames(try await store.attachmentUses(accountID: account), unsent: false)
        for file in moved {
            work.run {
                if wantedNow.contains(file.lastPathComponent) { try move(file, over: cache) } else { try FileManager.default.removeItem(at: file) }
            }
        }
        let waiting = stagingNames(uses.filter { $0.attachment.uploadState == .pending }), known = stagingNames(uses)
        for file in try contents(root.appending(path: "staging")) where !waiting.contains(file.lastPathComponent) {
            work.run {
                if known.contains(file.lastPathComponent) { try FileManager.default.removeItem(at: file) } else { try removeUnclaimed(file, now: now) }
            }
        }
        if let failure = work.failure { throw failure }
    }

    private var cache: URL { root.appending(path: "cache") }
    private var aside: URL { root.appending(path: "unsent") }

    private func cacheNames(_ uses: [AttachmentUse], unsent: Bool) -> Set<String> {
        Set(uses.lazy.filter { $0.isUnsent == unsent }.map { cacheURL($0.attachment, messageID: $0.messageID).lastPathComponent })
    }

    private func stagingNames(_ uses: [AttachmentUse]) -> Set<String> {
        Set(uses.map { stagingURL(messageID: $0.messageID).lastPathComponent })
    }

    private func contents(_ folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])
    }

    // `rename` replaces a file already there in one step; one name always holds the same bytes.
    private func move(_ file: URL, over folder: URL) throws {
        guard rename(file.path, folder.appending(path: file.lastPathComponent).path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func removeUnclaimed(_ file: URL, now: Date) throws {
        guard let written = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              now.timeIntervalSince(written) > Self.unclaimedLifetime else { return }
        try FileManager.default.removeItem(at: file)
    }
}

// One file that fails leaves the others their turn.
private struct FileWork {
    private(set) var failure: (any Error)?

    mutating func run(_ step: () throws -> Void) {
        do { try step() } catch { failure = failure ?? error }
    }
}
