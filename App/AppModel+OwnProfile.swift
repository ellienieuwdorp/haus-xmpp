import Foundation
import MessageStore
import XMPPProtocol

// The account's own picture and name. They are published only when the user changes them here; what another device or
// client published is read, never answered.
extension AppModel {
    var ownName: String? { ownNames[accountID] ?? preferences.string(forKey: "ownName.\(accountID)") }

    // Contacts can't read it either while last seen isn't shared: both need their presence subscription.
    var nameForContacts: String? { accountPreferences.lastSeen ? ownName : nil }

    func loadOwnProfile(account: String, client: XMPPClient) async {
        await loadAvatar(for: account)
        await loadOwnName(account: account, client: client)
    }

    func loadOwnName() async {
        guard !isDemo, session.isReady, let client else { return }
        await loadOwnName(account: accountID, client: client)
    }

    private func loadOwnName(account: String, client: XMPPClient) async {
        let name: String?
        do { name = try await client.fetchOwnName() } catch {
            return // a failed read is not a removed name
        }
        guard accountID == account, self.client === client else { return }
        ownNames[account] = name
        preferences.set(name, forKey: "ownName.\(account)")
    }

    func setOwnName(_ name: String) async {
        await changeProfile { client in try await client.publishName(name) }
    }

    // Nil removes it.
    func setOwnPicture(_ load: (@Sendable () async throws -> Data)?) async {
        guard let load else { return await changeProfile { try await $0.removePicture() } }
        // A photo may take a while to arrive from iCloud, so the connection is only chosen once it is here.
        let account = accountID
        do {
            let original = try await load()
            let picture = try await Task.detached { try OwnPicture.prepare(original) }.value
            guard accountID == account else { return }
            await changeProfile { try await $0.publishPicture(picture.png, side: picture.side) }
        } catch {
            if accountID == account { self.error = Self.profileProblem(error) }
        }
    }

    func askForPresence(of chatID: String, client: XMPPClient) async {
        do { try await client.sendSubscription(.subscribe, to: chatID, name: nameForContacts) } catch {
            // The next connection may ask again.
        }
    }

    // Shows what the server holds afterwards, also when a change was refused halfway.
    private func changeProfile(_ change: (XMPPClient) async throws -> Void) async {
        let account = accountID
        guard !isDemo else { return }
        guard session.isReady, let client else {
            error = Self.profileProblem(XMPPClientError.notConnected)
            return
        }
        do { try await change(client) } catch {
            if accountID == account { self.error = Self.profileProblem(error) }
        }
        guard accountID == account, self.client === client else { return }
        avatarChecked.remove(account)
        await loadOwnProfile(account: account, client: client)
    }

    static func profileProblem(_ failure: any Error) -> String {
        switch failure {
        case XMPPProfileError.visibleToEveryone:
            "Your server can’t keep this to your contacts; everyone could see it. Nothing was published."
        case is OwnPicture.Failure, XMPPProfileError.invalidPicture: "This picture can’t be used. Choose another one."
        case XMPPClientError.notConnected: "You’re offline. Try again when you’re connected."
        default: "Your profile couldn’t be changed. Try again."
        }
    }
}
