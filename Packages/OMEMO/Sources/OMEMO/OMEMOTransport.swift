import XMPPProtocol

extension OMEMOTransport {
    public func omemoDeviceEpoch() -> XMPPDeviceEpoch? { nil }
    public func publishedOMEMODevices(for jid: String, profile: XMPPOMEMOProfile) async throws -> [UInt32]? {
        try await fetchOMEMODevices(for: jid, profile: profile)
    }
    public func publishOMEMODevices(_ devices: [UInt32], replacing known: [UInt32], profile: XMPPOMEMOProfile) async throws {
        try await publishOMEMODevices(devices, profile: profile)
    }
}
