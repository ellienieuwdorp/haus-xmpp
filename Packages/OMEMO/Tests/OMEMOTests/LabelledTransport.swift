import OMEMO
import XMPPProtocol

// Labels are stored and read beside whatever a wrapper does to the list.
protocol WrapsTestTransport: OMEMOTransport { var base: TestTransport { get } }

extension WrapsTestTransport {
    func publishedOMEMODeviceList(for jid: String, profile: XMPPOMEMOProfile) async throws -> XMPPOMEMODeviceList? {
        guard let devices = try await publishedOMEMODevices(for: jid, profile: profile) else { return nil }
        return XMPPOMEMODeviceList(devices: devices, labels: profile == .modern ? await base.server.labels?[jid] ?? [:] : [:])
    }
    func publishOMEMODeviceList(_ list: XMPPOMEMODeviceList, replacing known: [UInt32], profile: XMPPOMEMOProfile) async throws {
        if profile == .modern { await base.server.label(base.account, list.labels) }
        try await publishOMEMODevices(list.devices, profile: profile)
    }
}

extension TestTransport: WrapsTestTransport { var base: TestTransport { self } }

extension PublicationServer {
    func label(_ jid: String, _ labels: [UInt32: XMPPOMEMODeviceLabel]) { self.labels?[jid] = labels }
    // From now on none is stored either.
    func stripLabels() { labels = nil }
}
