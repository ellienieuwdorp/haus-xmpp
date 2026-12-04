import Foundation

// One item for one of the account's own PEP nodes, and the options that node needs (XEP-0060 §7.1.5).
struct PEPPublication: Sendable {
    enum Access: String { case open, whitelist, presence }

    let node: String
    let item: String
    let access: Access
    // One item per device or chat, rather than a single one.
    var holdsMany = false
    var sendsLastItem = true

    private static func field(_ name: String, _ value: String) -> String { "<field var='pubsub#\(name)'><value>\(value)</value></field>" }

    private static func form(_ type: String, _ fields: String) -> String {
        "<x xmlns='jabber:x:data' type='submit'><field var='FORM_TYPE' type='hidden'>"
            + "<value>http://jabber.org/protocol/pubsub#\(type)</value></field>\(fields)</x>"
    }

    private var accessField: String { Self.field("access_model", access.rawValue) }

    private func fields(maximumItems: String = "max") -> String {
        accessField + Self.field("persist_items", "true") + (holdsMany ? Self.field("max_items", maximumItems) : "")
            + (sendsLastItem ? "" : Self.field("send_last_published_item", "never"))
    }

    var publishXML: String { publishXML(item, fields()) }

    private func publishXML(_ item: String, _ fields: String) -> String {
        "<pubsub xmlns='\(OMEMOWire.pubsub)'><publish node='\(node)'>\(item)</publish>"
            + "<publish-options>\(Self.form("publish-options", fields))</publish-options></pubsub>"
    }

    private func configureXML(_ fields: String) -> String {
        "<pubsub xmlns='\(OMEMOWire.pubsub)#owner'><configure node='\(node)'>\(Self.form("node_config", fields))</configure></pubsub>"
    }

    private func createXML(_ fields: String) -> String {
        "<pubsub xmlns='\(OMEMOWire.pubsub)'><create node='\(node)'/>"
            + "<configure>\(Self.form("node_config", fields))</configure></pubsub>"
    }

    // Only a refusal shows that a server wants a number: ejabberd takes `max` without advertising it on the account.
    private func setOptions(_ request: (String) -> String, send: @Sendable (String) async throws -> Void) async throws {
        do { try await send(request(fields())) } catch XMPPIQError.stanza(let condition)
            where holdsMany && ["bad-request", "not-acceptable", "resource-constraint"].contains(condition) {
            try await send(request(fields(maximumItems: "255")))
        }
    }

    // A missing node is created with its options: one that a publish makes keeps a single item until it is configured.
    private func prepareNode(send: @Sendable (String) async throws -> Void) async throws {
        do { try await setOptions(configureXML, send: send) } catch XMPPIQError.stanza(condition: "item-not-found") {
            do { try await setOptions(createXML, send: send) } catch XMPPIQError.stanza(condition: "conflict") {
                try await setOptions(configureXML, send: send)
            }
        }
    }

    // `latestItem` rebuilds an item that others write too.
    func publish(latestItem: (@Sendable () async throws -> String)? = nil, send: @Sendable (String) async throws -> Void) async throws {
        do { return try await send(publishXML) } catch XMPPIQError.stanza {
            // Other options on the node, or options the server cannot check: answered once, by preparing the node and
            // publishing with the access model as the only precondition.
        }
        do { try await prepareNode(send: send) } catch XMPPIQError.stanza where !holdsMany {
            // The publish itself still checks the access model. A node of many items might drop those of other devices.
        }
        try await send(publishXML(try await latestItem?() ?? item, accessField))
    }
}

extension XMPPClient {
    /// XEP-0490: publishes one chat's displayed state with the node options the XEP requires.
    public func publishDisplayedSync(_ item: XMPPDisplayedItem) async throws {
        try await publish(DisplayedSync.publication(item), on: generation)
    }

    public func publishOMEMODevices(_ devices: [UInt32], profile: XMPPOMEMOProfile) async throws {
        try await publish(deviceList(devices, profile: profile), on: generation)
    }

    /// `known` is the list `devices` was made from. If the node has to be prepared first, the same change is made to the list
    /// as it is by then.
    public func publishOMEMODevices(_ devices: [UInt32], replacing known: [UInt32], profile: XMPPOMEMOProfile) async throws {
        guard let account = OMEMOWire.bareJID(boundJID) else { throw XMPPClientError.notConnected }
        let token = generation
        try await publish(deviceList(devices, profile: profile), on: token) {
            let latest = try await self.fetchOMEMODevices(for: account, profile: profile, on: token)
            let removed = Set(known).subtracting(devices), added = Set(devices).subtracting(known).subtracting(latest)
            return try await self.deviceList(latest.filter { !removed.contains($0) } + added.sorted(), profile: profile).item
        }
    }

    private func deviceList(_ devices: [UInt32], profile: XMPPOMEMOProfile) throws -> PEPPublication {
        let item = "<item id='current'>\(try OMEMOWire.devicesXML(devices, profile: profile))</item>"
        return PEPPublication(node: profile.devicesNode, item: item, access: .open)
    }

    private func fetchOMEMODevices(for account: String, profile: XMPPOMEMOProfile, on token: UUID) async throws -> [UInt32] {
        guard generation == token else { throw XMPPClientError.connectionClosed }
        return try await fetchOMEMODevices(for: account, profile: profile)
    }

    public func publishOMEMOBundle(_ bundle: XMPPOMEMOBundle) async throws {
        let modern = bundle.profile == .modern
        let item = "<item id='\(modern ? String(bundle.deviceID) : "current")'>\(try OMEMOWire.bundleXML(bundle))</item>"
        try await publish(PEPPublication(node: bundle.profile.bundlesNode(deviceID: bundle.deviceID), item: item, access: .open,
                                         holdsMany: modern), on: generation)
    }

    private func publish(_ publication: PEPPublication, on token: UUID, latestItem: (@Sendable () async throws -> String)? = nil) async throws {
        try await publication.publish(latestItem: latestItem) { try await self.sendPublication($0, on: token) }
    }

    // Every step belongs to the stream it began on: a later one may be another account's.
    private func sendPublication(_ xml: String, on token: UUID) async throws {
        guard generation == token else { throw XMPPClientError.connectionClosed }
        _ = try await requestIQ(type: "set", to: nil, payload: xml)
    }
}
