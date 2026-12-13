import Foundation
import CSQLite
import Darwin
import Testing
@testable import MessageStore

// A parked store has closed SQLite and the transport lock file, so it holds no fcntl lock on the database or its
// sidecars and no descriptor on a lock another holder has; the next call reopens the same file at the same schema, and
// only while the process allows it.
@Suite(.serialized) struct ParkingTests {
    private let account = "alice@example.org"

    private func temporaryStore() throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "parking-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, directory.appending(path: "messages.sqlite"))
    }

    // Every descriptor of this process on a file in `directory`, by the file's name. POSIX record locks belong to the
    // process, so a file it has no descriptor on holds none.
    private func openDescriptors(in directory: URL) -> [Int32: String] {
        guard let resolved = realpath(directory.path, nil) else { return [:] }
        let prefix = String(cString: resolved) + "/"
        free(resolved)
        var found: [Int32: String] = [:]
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        // The soft limit can exceed 100,000. Enumerate open descriptors, falling back to the full range
        // when the process cannot list its descriptor directory.
        let open = try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").compactMap { Int32($0) }
        let descriptors = open?.isEmpty == false ? open : nil
        for descriptor in descriptors ?? Array(0..<getdtablesize()) where fcntl(descriptor, F_GETPATH, &path) != -1 {
            let name = String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if name.hasPrefix(prefix) { found[descriptor] = String(name.dropFirst(prefix.count)) }
        }
        return found
    }

    private func storeDescriptors(in directory: URL) -> Set<String> { Set(openDescriptors(in: directory).values) }

    private func transportLockDescriptors(in directory: URL) -> Set<Int32> {
        Set(openDescriptors(in: directory).filter { $0.value == "messages.sqlite.transport-lock" }.keys)
    }

    // flock conflicts between open file descriptions of one process too, so a fresh one sees the store's lease.
    private func transportLockIsFree(_ url: URL) -> Bool {
        let descriptor = open(url.path + ".transport-lock", O_RDWR | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return false }
        flock(descriptor, LOCK_UN)
        return true
    }

    private func seeded(_ url: URL) async throws -> MessageStore {
        let store = try MessageStore(url: url)
        try await store.upsertChat(accountID: account, chatID: "bob@example.org", title: "Bob")
        _ = try await store.chats(accountID: account)
        return store
    }

    @Test func aParkedStoreKeepsNoDescriptorOnTheDatabaseOrItsSidecars() async throws {
        let (directory, url) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await seeded(url)
        try await store.acquireTransportOwnership()
        try await store.releaseTransportOwnership()
        let open = storeDescriptors(in: directory)
        #expect(open.isSuperset(of: ["messages.sqlite", "messages.sqlite-shm"]), "the probe sees an idle WAL connection: \(open)")

        try await store.park()
        #expect(storeDescriptors(in: directory).isEmpty)
        #expect(transportLockIsFree(url))
        try await store.park()

        #expect(try await store.chats(accountID: account).map(\.id) == ["bob@example.org"], "the next call reopens the same file")
        #expect(storeDescriptors(in: directory).contains("messages.sqlite"))
        try await store.acquireTransportOwnership()
        #expect(!transportLockIsFree(url), "the lease locks the inode it always locked")
        try await store.close()
        #expect(storeDescriptors(in: directory).isEmpty)
    }

    @Test func parkingRefusesWhileTheLeaseIsHeld() async throws {
        let (directory, url) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await seeded(url)
        try await store.acquireTransportOwnership()
        await #expect(throws: MessageStoreError.parkingRefused) { try await store.park() }
        #expect(await store.holdsTransportOwnership)
        #expect(try await store.chats(accountID: account).count == 1)
        try await store.releaseTransportOwnership()
        try await store.park()
        #expect(storeDescriptors(in: directory).isEmpty)
        try await store.close()
    }

    @Test func reopeningRefusesAReplacedFileAndAnOlderSchema() async throws {
        let (directory, url) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await seeded(url)
        try await store.park()
        let copy = directory.appending(path: "copy.sqlite")
        try FileManager.default.copyItem(at: url, to: copy)
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        try FileManager.default.moveItem(at: copy, to: url)
        await #expect(throws: MessageStoreError.replaced) { try await store.chats(accountID: account) }
        await #expect(throws: MessageStoreError.replaced) { try await store.acquireTransportOwnership() }
        #expect(storeDescriptors(in: directory).isEmpty)
        try await store.close()

        let older = try await seeded(url)
        try await older.park()
        #expect(sqliteExecute(url: url, sql: "PRAGMA user_version=\(MessageStore.currentSchemaVersion - 1)"))
        await #expect(throws: MessageStoreError.upgradeRequired(MessageStore.currentSchemaVersion - 1)) {
            try await older.chats(accountID: account)
        }
        #expect(storeDescriptors(in: directory).isEmpty, "a refused reopen closes what it opened")
        #expect(sqliteRows(url: url, sql: "PRAGMA user_version") == [["\(MessageStore.currentSchemaVersion - 1)"]], "and migrates nothing")
        try await older.close()
    }

    @Test func openingAndReopeningRefuseWhileTheGateIsClosed() async throws {
        let (directory, url) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await seeded(url)
        try await store.park()
        await MessageStore.$reopeningOverride.withValue(false) {
            await #expect(throws: MessageStoreError.suspended) { try await store.chats(accountID: account) }
            await #expect(throws: MessageStoreError.suspended) { try await store.acquireTransportOwnership() }
            #expect(throws: MessageStoreError.suspended) { try MessageStore(url: url) }
            #expect(storeDescriptors(in: directory).isEmpty, "neither a reopen nor a new store opened SQLite")
            #expect(transportLockIsFree(url))
        }
        #expect(try await store.chats(accountID: account).count == 1)
        try await store.close()
        await #expect(throws: MessageStoreError.closed) { try await store.chats(accountID: account) }
    }

    @Test func closingAParkedStoreLeavesItClosed() async throws {
        let (directory, url) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await seeded(url)
        try await store.park()
        try await store.close()
        await #expect(throws: MessageStoreError.closed) { try await store.chats(accountID: account) }
        try await store.park()
        #expect(storeDescriptors(in: directory).isEmpty)
    }

    @Test func aParkedStoreKeepsNoDescriptorOnATransportLockHeldElsewhere() async throws {
        let (directory, url) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await seeded(url)
        let holder = open(url.path + ".transport-lock", O_RDWR | O_CLOEXEC)
        try #require(holder >= 0)
        #expect(flock(holder, LOCK_EX | LOCK_NB) == 0)
        #expect(transportLockDescriptors(in: directory).count == 2, "the store's and the holder's")

        try await store.park()
        #expect(transportLockDescriptors(in: directory) == [holder])
        #expect(storeDescriptors(in: directory) == ["messages.sqlite.transport-lock"], "only the holder's")
        await #expect(throws: MessageStoreError.transportOwnedElsewhere) { try await store.acquireTransportOwnership() }
        try await store.park()
        #expect(transportLockDescriptors(in: directory) == [holder], "a refused lease leaves nothing open after parking")

        flock(holder, LOCK_UN)
        close(holder)
        try await store.acquireTransportOwnership()
        #expect(!transportLockIsFree(url), "the reopened file is the one every holder locks")
        let other = try MessageStore(url: url)
        await #expect(throws: MessageStoreError.transportOwnedElsewhere) { try await other.acquireTransportOwnership() }
        try await store.releaseTransportOwnership()
        try await store.park()
        try await other.acquireTransportOwnership()
        await #expect(throws: MessageStoreError.transportOwnedElsewhere) { try await store.acquireTransportOwnership() }
        try await other.close()
        try await store.acquireTransportOwnership()
        try await store.close()
        #expect(storeDescriptors(in: directory).isEmpty)
    }

    @Test func aLeaseRefusesAReplacedTransportLockFile() async throws {
        let (directory, url) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await seeded(url)
        try await store.park()
        let lock = url.path + ".transport-lock"
        try FileManager.default.removeItem(atPath: lock)
        #expect(FileManager.default.createFile(atPath: lock, contents: nil))

        await #expect(throws: MessageStoreError.replaced) { try await store.acquireTransportOwnership() }
        #expect(!(await store.holdsTransportOwnership))
        #expect(transportLockDescriptors(in: directory).isEmpty, "the refused file is closed again")
        #expect(transportLockIsFree(url))
        try await store.close()
        #expect(storeDescriptors(in: directory).isEmpty)
    }

    @Test func closingLeavesNoDescriptorOnTheTransportLock() async throws {
        let (directory, url) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let idle = try await seeded(url)
        try await idle.close()
        #expect(storeDescriptors(in: directory).isEmpty, "without the lease")

        let leased = try await seeded(url)
        try await leased.acquireTransportOwnership()
        try await leased.close()
        #expect(storeDescriptors(in: directory).isEmpty, "with the lease")
        #expect(transportLockIsFree(url))

        let busy = try await seeded(url)
        try await busy.acquireTransportOwnership()
        let statement = try await busy.unfinalizedStatement()
        await #expect(throws: MessageStoreError.self) { try await busy.close() }
        #expect(storeDescriptors(in: directory).contains("messages.sqlite"), "SQLite refused to close")
        #expect(transportLockDescriptors(in: directory).isEmpty, "the lock file closed anyway")
        #expect(transportLockIsFree(url))
        sqlite3_finalize(OpaquePointer(bitPattern: statement))
        try await busy.close()
        #expect(storeDescriptors(in: directory).isEmpty)
    }
}

extension MessageStore {
    // A statement prepared and left unfinalized, as a bit pattern: `sqlite3_close` fails with SQLITE_BUSY until it is
    // finalized.
    fileprivate func unfinalizedStatement() throws -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(try connection.handle, "SELECT 1", -1, &statement, nil) == SQLITE_OK else {
            throw MessageStoreError.closed
        }
        return Int(bitPattern: statement)
    }
}
