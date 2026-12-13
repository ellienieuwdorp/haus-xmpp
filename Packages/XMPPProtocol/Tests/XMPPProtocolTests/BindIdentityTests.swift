import Testing
@testable import XMPPProtocol

// RFC 6120 §7.7: the server chooses the resource and the canonical spelling of the account, never another account.
@Suite(.serialized) struct BindIdentityTests {
    @Test(arguments: [("ellie@localhost/phone", true), ("mallory@localhost/phone", false), ("localhost/phone", false)])
    func boundAccountMustBeTheOneThatSignedIn(bound: String, accepted: Bool) async throws {
        let server = try await LoopbackServer.start()
        defer { Task { await server.stop() } }
        let client = server.client()
        let drain = Task { for await _ in client.events {} }
        defer { drain.cancel() }
        let port = server.port
        // Signed in as typed; the server answers with its own spelling.
        let connecting = Task { try await client.connect(host: "127.0.0.1", port: port, domain: "LocalHost", username: "Ellie", password: "synthetic") }
        try await server.authenticate(features: "")
        let bind = try await server.next()
        let id = try #require(bind.attributes["id"])
        try await server.send("<iq type='result' id='\(id)'><bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'><jid>\(bound)</jid></bind></iq>")
        if accepted {
            _ = try await connecting.value
            await client.disconnect()
        } else {
            await #expect(throws: XMPPIdentityError.boundAccountMismatch) { try await connecting.value }
        }
    }
}
