import XCTest
import Foundation
import MessageStore
import MessagingCore
import OMEMO
import XMPPProtocol
@testable import HausXMPP

extension AccountTransferTests {
    // A device trusted automatically arrives as such, and a verified contact's next device still waits.
    func testAMoveKeepsWhoIsVerifiedAndWhatWasTrustedAutomatically() async throws {
        let verified = "bob@localhost", unverified = "carol@localhost"
        let source = try makeInstall(), target = try makeInstall(), server = LifecyclePublicationServer()
        func addDevice(of contact: String) async throws {
            let store = try MessageStore(url: source.root.appending(path: "\(UUID()).sqlite"))
            source.stores.append(store)
            let service = OMEMOService(store: store, protection: try StateProtection(key: Data(repeating: 7, count: 32)))
            try await service.initialize(account: contact, transport: LocalPublicationFixture(account: contact, server: server))
        }
        let transport = LocalPublicationFixture(account: account, server: server)
        func devices(of contact: String, _ service: OMEMOService) async throws -> [EncryptionDevice] {
            try await service.refreshDevices(account: account, peer: contact, profile: .legacy, transport: transport).devices.filter { $0.jid == contact }
        }
        for (install, byte) in [(source, UInt8(1)), (target, 2)] {
            try PreUpgradeSnapshot.keychainSet(service: install.locations.encryptionService, account: install.locations.storageID,
                                               data: Data(repeating: byte, count: 32))
        }
        let store = try source.openStore(), service = try source.encryption(store)
        try await service.initialize(account: account, transport: transport)
        for contact in [verified, unverified] { try await addDevice(of: contact) }
        let first = try await devices(of: verified, service), known = try await devices(of: unverified, service)
        try await service.setTrust(account: account, deviceID: XCTUnwrap(first.first).id, trust: .verified)

        let code = TransferCode.generate()
        let archive = source.transfer.archive(of: try await export(source, store: store, code: code))
        let fresh = try target.openStore()
        let staged = try target.transfer.stage(archive: archive, code: code)
        try await fresh.acquireTransportOwnership()
        try await target.transfer.commit(staged, store: fresh, now: now)

        let restored = try target.encryption(try target.openStore())
        let arrived = try await restored.overview(account: account, peer: unverified).devices.filter { $0.jid == unverified }
        XCTAssertEqual(arrived, known)
        XCTAssertEqual(arrived.map(\.trust), [.automatic])
        for contact in [verified, unverified] { try await addDevice(of: contact) }
        let guarded = try await devices(of: verified, restored), open = try await devices(of: unverified, restored)
        XCTAssertEqual(Set(guarded.map(\.trust)), [.verified, .undecided])
        XCTAssertEqual(open.map(\.trust), [.automatic, .automatic])
    }
}
