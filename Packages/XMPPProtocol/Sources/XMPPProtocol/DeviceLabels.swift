import Foundation

/// XEP-0384 0.9.1 §5.3.1: a device's name, signed with its identity key. Unverified as read here, so never shown.
public struct XMPPOMEMODeviceLabel: Sendable, Equatable {
    public let text: String
    public let signature: Data
    public init(text: String, signature: Data) { self.text = text; self.signature = signature }
}

public struct XMPPOMEMODeviceList: Sendable, Equatable {
    public var devices: [UInt32]
    /// Of the devices that carry a signed label. Only OMEMO 2 has them.
    public var labels: [UInt32: XMPPOMEMODeviceLabel]
    public init(devices: [UInt32], labels: [UInt32: XMPPOMEMODeviceLabel] = [:]) { self.devices = devices; self.labels = labels }
}

extension OMEMOWire {
    private static let maximumLabelLength = 1_024

    // One without its signature must be ignored, so it reads as no label.
    static func labels(in list: XMLNode) -> [UInt32: XMPPOMEMODeviceLabel] {
        var labels: [UInt32: XMPPOMEMODeviceLabel] = [:]
        for device in list.children {
            guard let id = try? id(device.attributes["id"]), let text = device.attributes["label"], text.utf8.count <= maximumLabelLength,
                  let encoded = device.attributes["labelsig"], let signature = Data(base64Encoded: encoded), signature.count == 64 else { continue }
            labels[id] = XMPPOMEMODeviceLabel(text: text, signature: signature)
        }
        return labels
    }

    // XML 1.0 §3.3.3: a bare line break or tab in an attribute reads as a space, which the signature does not cover.
    static func attributes(of label: XMPPOMEMODeviceLabel?) -> String {
        label.map { label in
            let text = xmlEscaped(label.text).unicodeScalars.map { "\t\n\r".unicodeScalars.contains($0) ? "&#\($0.value);" : String($0) }.joined()
            return " label='\(text)' labelsig='\(label.signature.base64EncodedString())'"
        } ?? ""
    }
}

extension XMPPClient {
    /// Nil when no list is published: no node, or a node without an item. A published list can be empty.
    public func publishedOMEMODeviceList(for jid: String, profile: XMPPOMEMOProfile) async throws -> XMPPOMEMODeviceList? {
        guard OMEMOWire.bareJID(jid) == jid else { throw XMPPClientError.invalidConfiguration }
        do {
            let query = "<pubsub xmlns='\(OMEMOWire.pubsub)'><items node='\(profile.devicesNode)' max_items='1'/></pubsub>"
            let response = try await requestIQ(type: "get", to: jid, payload: query), isOwn = jid == OMEMOWire.bareJID(boundJID)
            return try Self.logged(response, "\(profile.rawValue) device list") { try Self.decodeDeviceList(response, profile: profile, isOwn: isOwn) }
        } catch XMPPIQError.stanza(condition: "item-not-found") { return nil }
    }

    public func publishedOMEMODevices(for jid: String, profile: XMPPOMEMOProfile) async throws -> [UInt32]? {
        try await publishedOMEMODeviceList(for: jid, profile: profile)?.devices
    }

    // A node with no item publishes no list, like a missing node.
    static func decodeDeviceList(_ response: XMLNode, profile: XMPPOMEMOProfile, isOwn: Bool = false) throws -> XMPPOMEMODeviceList? {
        let items = try pubsubItems(response, node: profile.devicesNode)
        guard !items.children.isEmpty else { return nil }
        let devices = try OMEMOWire.parseDeviceItem(items, profile: profile, isOwn: isOwn)
        return XMPPOMEMODeviceList(devices: devices, labels: profile == .modern ? OMEMOWire.labels(in: items.children[0].children[0]) : [:])
    }

    /// `known` is the published list `list` was made from. If the node has to be prepared first, the same change is made to the
    /// list as it is by then.
    public func publishOMEMODeviceList(_ list: XMPPOMEMODeviceList, replacing known: [UInt32], profile: XMPPOMEMOProfile) async throws {
        guard let account = OMEMOWire.bareJID(boundJID) else { throw XMPPClientError.notConnected }
        let token = generation
        try await publish(deviceList(list, profile: profile), on: token) {
            let latest = try await self.latestDeviceList(of: account, profile: profile, on: token)
            let removed = Set(known).subtracting(list.devices), added = Set(list.devices).subtracting(known).subtracting(latest.devices)
            let merged = XMPPOMEMODeviceList(devices: latest.devices.filter { !removed.contains($0) } + added.sorted(),
                                             labels: latest.labels.merging(list.labels) { theirs, _ in theirs })
            return try await self.deviceList(merged, profile: profile).item
        }
    }

    func deviceList(_ list: XMPPOMEMODeviceList, profile: XMPPOMEMOProfile) throws -> PEPPublication {
        let item = "<item id='current'>\(try OMEMOWire.devicesXML(list.devices, labels: list.labels, profile: profile))</item>"
        return PEPPublication(node: profile.devicesNode, item: item, access: .open)
    }

    private func latestDeviceList(of account: String, profile: XMPPOMEMOProfile, on token: UUID) async throws -> XMPPOMEMODeviceList {
        guard generation == token else { throw XMPPClientError.connectionClosed }
        return try await publishedOMEMODeviceList(for: account, profile: profile) ?? XMPPOMEMODeviceList(devices: [])
    }
}
