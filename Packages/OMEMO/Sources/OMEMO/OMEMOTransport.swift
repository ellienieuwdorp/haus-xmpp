import XMPPProtocol

extension OMEMOTransport {
    public func omemoDeviceEpoch() -> XMPPDeviceEpoch? { nil }
    public func publishOMEMODevices(_ devices: [UInt32], replacing known: [UInt32], profile: XMPPOMEMOProfile) async throws {
        try await publishOMEMODevices(devices, profile: profile)
    }
}
