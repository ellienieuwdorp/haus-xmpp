import OMEMO
import XMPPProtocol

struct DeviceRefreshFailure {
    let detail: String
    let explanation: String

    init(_ error: any Error) {
        if case .stanza(let condition)? = error as? XMPPIQError { detail = condition } else { detail = String(describing: error).prefix(80).description }
        let friendly = switch detail {
        case "remote-server-not-found", "remote-server-timeout": "Their server could not be reached. Try again in a moment."
        case "forbidden", "not-authorized", "not-allowed": "Their server refused to share their devices."
        default: "Could not fetch encryption devices."
        }
        explanation = (error as? OMEMOError)?.errorDescription ?? friendly
    }
}

extension EncryptionOverview {
    func refreshSummary(account: String, peer: String, contact: String) -> String {
        [peer, account].map { owner in
            let advertised = advertisedDevices[owner] ?? 0, missing = unavailableDevices[owner] ?? 0
            let active = devices.filter { device in
                device.jid == owner && device.active && concernsSending(device) && !(owner == account && device.deviceID == localDeviceID)
            }.count
            return "\(owner == account ? "you" : contact): \(advertised) advertised, \(active) usable" + (missing > 0 ? ", \(missing) without keys" : "")
        }.joined(separator: " · ")
    }
}

// Why a chat uses older encryption, and whom its messages miss.
enum EncryptionVersionCopy {
    static func notes(_ overview: EncryptionOverview, account: String, peer: String, name: String) -> [String] {
        var notes: [String] = []
        if overview.profile == .legacy, overview.isPeerKnown {
            let owners = Set(overview.unconfirmedDevices.map(\.jid))
            let reason = switch (owners.contains(account), owners.contains(peer) && peer != account) {
            case (true, true): "You and \(name) have devices not known to support newer encryption, so this chat uses the older kind."
            case (true, false): "One of your devices isn’t known to support newer encryption, so this chat uses the older kind."
            case (false, true): "\(name) has a device not known to support newer encryption, so this chat uses the older kind."
            case (false, false): "This chat uses older encryption."
            }
            notes.append("\(reason) Messages stay encrypted, but servers can see reactions, receipts and unsends.")
        }
        let missed = [(account, "your"), (peer, "\(name)’s")].compactMap { owner, label in
            overview.otherVersionOnlyDevices[owner].map { "\($0) of \(label) devices" }
        }
        if overview.hasIncompatibleDevices {
            notes.append("\(missed.isEmpty ? "Some devices" : missed.joined(separator: " and ")) can’t read what is sent here.")
        }
        return notes
    }
}
