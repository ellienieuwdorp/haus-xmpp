import Foundation
import Testing
@testable import MessageStore

private let account = "me@example.org", room = "room@muc.example.org"
private let maya = "maya@example.org", sam = "sam@example.org", other = "maya@elsewhere.example"

struct PeerNamesTests {
    @Test func theNameTheUserKnowsComesBeforeTheOneThePersonChose() async throws {
        try await withEncryptedStore(account: account) { store, _ in
            func name() async throws -> String? { try await store.peerNames(accountID: account).name(of: maya, in: room) }
            try await store.upsertChat(accountID: account, chatID: maya, title: maya)
            #expect(try await name() == nil, "a chat titled by its address names nobody")
            try await store.savePeerNames(accountID: account, from: .room(room), [maya: "trailmaya"])
            #expect(try await name() == "trailmaya")
            #expect(try await store.peerNames(accountID: account).name(of: maya) == nil, "a nickname is the room's own")
            try await store.savePeerNames(accountID: account, from: .published, [maya: "Maya B."])
            #expect(try await name() == "Maya B.")
            try await store.savePeerNames(accountID: account, from: .roster, [maya: "Maya from work"])
            #expect(try await name() == "Maya from work")
            try await store.upsertChat(accountID: account, chatID: maya, title: "Maya Berg")
            #expect(try await name() == "Maya Berg")
            let link = ContactLink(accountID: account, jid: maya, contactIdentifier: "c", source: .picker, displayName: "Mum", isReachable: true)
            try await store.saveContactLink(link)
            #expect(try await name() == "Mum")
            #expect(try await store.peerNames(accountID: "other@example.org") == PeerNames())
        }
    }

    @Test func savingSaysWhetherANameChanged() async throws {
        try await withEncryptedStore(account: account) { store, _ in
            #expect(try await store.savePeerNames(accountID: account, from: .roster, [maya: "Maya", sam: "Sam", account: "Me"]))
            #expect(try await !store.savePeerNames(accountID: account, from: .roster, [maya: " Maya "]))
            #expect(try await store.savePeerNames(accountID: account, from: .roster, [sam: "Sam"], replacingAll: true))
            #expect(try await store.savePeerNames(accountID: account, from: .published, [sam: "Sammy"]))
            #expect(try await store.savePeerNames(accountID: account, from: .roster, [sam: nil]))
            let names = try await store.peerNames(accountID: account)
            #expect(names.name(of: maya) == nil && names.name(of: sam) == "Sammy" && names.name(of: account) == nil)
        }
    }

    @Test func peopleWhoWouldShowTheSameNameAreToldApartByAddress() async throws {
        func names(_ nicknames: [String: String], roster: [String: String] = [:]) async throws -> [String: String] {
            var result: [String: String] = [:]
            try await withEncryptedStore(account: account) { store, _ in
                try await store.savePeerNames(accountID: account, from: .room(room), nicknames)
                try await store.savePeerNames(accountID: account, from: .roster, roster)
                result = try await store.peerNames(accountID: account).names(in: room, including: [sam])
            }
            return result
        }
        #expect(try await names([maya: "Maya"]) == [maya: "Maya", sam: "sam"])
        #expect(try await names([maya: "Maya", other: "MÁYA\u{200D}"]) == [maya: "Maya (\(maya))", other: "MÁYA\u{200D} (\(other))", sam: "sam"])
        // The person the user named keeps the name; whoever took it as a nickname does not.
        #expect(try await names([other: "Mum"], roster: [maya: "Mum", sam: "Sam"])[other] == "Mum")
        #expect(try await names([maya: "x", other: "Mum"], roster: [maya: "Mum"]) == [maya: "Mum", other: "Mum (\(other))", sam: "sam"])
        #expect(try await names([maya: "you"])[maya] == "you (\(maya))", "the account's own messages say You")
    }

    @Test func aNicknameIsOneShortLineOfVisibleText() {
        let cases: [(String, String?)] = [
            ("  Maya \n\t B. ", "Maya B."), ("Maya\u{202E}nimda\u{2066}\u{200F}", "Mayanimda"), ("\u{200B}\u{2060}\u{3164} \u{2800}", nil), ("", nil),
            ("\u{0000}\u{0007}Bell", "Bell"), ("👩‍👩‍👧 Fam", "👩‍👩‍👧 Fam"), (String(repeating: "a", count: 90), String(repeating: "a", count: 40)),
            ("Z" + String(repeating: "\u{0301}", count: 30), "Z\u{0301}\u{0301}\u{0301}"),
            ("sam@example.org", nil), ("Sam ＠ example.org", nil), ("@sam", "@sam"),
        ]
        for (text, shown) in cases { #expect(PeerNames.cleanNickname(text) == shown, "\(text.debugDescription)") }
    }

    @Test func anAddressFallsBackToItsLocalPartOrNickname() {
        #expect(PeerNames.fallback(for: maya) == "maya")
        #expect(PeerNames.fallback(for: room + "/Maya B.") == "Maya B.")
        #expect(PeerNames.fallback(for: "example.org") == "example.org")
    }
}
