extension XMPPClient {
    /// Takes another of the account's devices' bundle back. OMEMO 2 keeps every bundle in one node, as an item per device;
    /// legacy OMEMO has a node per device.
    public func retractOMEMOBundle(deviceID: UInt32, profile: XMPPOMEMOProfile) async throws {
        do { _ = try await requestIQ(type: "set", to: nil, payload: Self.bundleRetractionXML(deviceID: deviceID, profile: profile)) }
        catch XMPPIQError.stanza(condition: "item-not-found") {
            // Nothing was published.
        }
    }

    static func bundleRetractionXML(deviceID: UInt32, profile: XMPPOMEMOProfile) -> String {
        let node = profile.bundlesNode(deviceID: deviceID)
        return profile == .legacy ? "<pubsub xmlns='\(OMEMOWire.pubsub)#owner'><delete node='\(node)'/></pubsub>"
            : "<pubsub xmlns='\(OMEMOWire.pubsub)'><retract node='\(node)'><item id='\(deviceID)'/></retract></pubsub>"
    }
}
