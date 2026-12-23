import XMPPProtocol

extension OMEMOTransport {
    public func omemoDeviceEpoch() -> XMPPDeviceEpoch? { nil }
    public func publishedOMEMODevices(for jid: String, profile: XMPPOMEMOProfile) async throws -> [UInt32]? {
        try await fetchOMEMODevices(for: jid, profile: profile)
    }
    public func publishedOMEMODeviceList(for jid: String, profile: XMPPOMEMOProfile) async throws -> XMPPOMEMODeviceList? {
        try await publishedOMEMODevices(for: jid, profile: profile).map { XMPPOMEMODeviceList(devices: $0) }
    }
    public func publishOMEMODeviceList(_ list: XMPPOMEMODeviceList, replacing known: [UInt32], profile: XMPPOMEMOProfile) async throws {
        try await publishOMEMODevices(list.devices, profile: profile)
    }
}
