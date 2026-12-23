import Foundation
import OMEMOCrypto
import XMPPProtocol

// A client can publish OMEMO 2 keys and still not read this app's content: slixmpp-omemo 2.2.0 refuses the XEP-0420 envelope,
// build 19 waits for approval. A signed label (XEP-0384 §5.3.1) or content in OMEMO 2 shows that it does; group content too,
// as build 19 writes to a group only after approving its devices.
extension AccountEncryptionState {
    mutating func notePublishedLabels(_ labels: [UInt32: XMPPOMEMODeviceLabel], of owner: String) {
        for device in devices where device.jid == owner && device.profile == .modern && device.active && !isProven(device) {
            if let label = labels[device.deviceID], label.isSigned(with: device.identityKey) { noteProof(of: device) }
        }
    }

    mutating func noteProof(of device: EncryptionDevice) { provenDevices?.insert(device.id) }

    func isProven(_ device: EncryptionDevice) -> Bool { provenDevices?.contains(device.id) == true }

    mutating func seedProvenDevices(account: String) {
        guard provenDevices == nil else { return }
        let chats = Set(profiles.filter { $0.value == .modern }.keys)
        provenDevices = Set(devices.filter { device in
            guard device.active, device.profile == .modern, device.trust.permitsEncryption else { return false }
            return chats.contains(device.jid) || !chats.isEmpty && device.jid == account
        }.map(\.id))
    }
}

extension XMPPOMEMODeviceLabel {
    static let ownText = "Haus"

    init(signedBy engine: OMEMOEngine) throws {
        self.init(text: Self.ownText, signature: try engine.sign(Data(Self.ownText.utf8)))
    }

    func isSigned(with identityKey: Data) -> Bool {
        (try? OMEMOEngine.verifySignature(signature, for: Data(text.utf8), identityKey: identityKey, profile: .modern)) == true
    }
}
