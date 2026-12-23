import MessagingCore
import OMEMO
import SwiftUI

// A device of someone verified can’t be reached with newer encryption, by a fault or on purpose: sending waits or uses the older kind.
struct VersionChoice: Equatable {
    static let wait = "Wait", send = "Send Anyway", symbol = "lock.trianglebadge.exclamationmark"
    static let missing = "Newer encryption missing"

    let title: String
    let message = "Your messages wait, because a server may be hiding it. With older encryption, servers can see reactions, receipts and unsends."
    let devices: Set<String>

    init?(_ overview: EncryptionOverview?, account: String, name: String) {
        // A device waiting for approval comes first.
        guard let overview, overview.needsVersionChoice, !overview.needsTrust else { return nil }
        let owners = Set(overview.withheldDevices.map(\.jid))
        let whose = [owners == [account] ? nil : name, owners.contains(account) ? "your other device" : nil].compactMap(\.self)
        title = "Newer encryption is missing for \(whose.joined(separator: " and "))"
        devices = Set(overview.withheldDevices.map(\.id))
    }
}

extension AppModel {
    func versionChoice(in chatID: String) -> VersionChoice? {
        guard !isGroup(chatID), !isMessageRequest(chatID) else { return nil }
        return VersionChoice(shownOverview(for: chatID), account: accountID, name: chatName(for: chatID))
    }

    func useOlderEncryption(in chatID: String, _ choice: VersionChoice) async {
        guard hasTransportOwnership, transportWanted, !quiescing, let encryption = engine.encryption else { return }
        engine.activeOperations += 1
        defer { engine.activeOperations -= 1 }
        let account = accountID, token = engine.generation
        do { try await encryption.useOlderEncryption(account: account, peer: chatID, shown: choice.devices) } catch {
            guard engine.generation == token else { return }
            self.error = error as? OMEMOError == .concurrentChange
                ? "Newer encryption is now missing for more devices. Look at the chat again before you choose."
                : "Could not change the encryption of this chat. Try again."
            return await loadEncryptionDetails(for: chatID, refreshFromServer: false)
        }
        guard engine.generation == token, accountID == account else { return }
        encryptionAttention.trustDecided(in: chatID)
        await loadEncryptionDetails(for: chatID, force: true)
        guard engine.generation == token, accountID == account else { return }
        startOutbox()
    }
}

struct VersionChoiceSection: View {
    let model: AppModel
    let chatID: String

    var body: some View {
        if let choice = model.versionChoice(in: chatID) {
            Section {
                Label(choice.title, systemImage: VersionChoice.symbol).font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
                Button(VersionChoice.send) { Task { await model.useOlderEncryption(in: chatID, choice) } }
                    .listRowButton()
                    .accessibilityIdentifier("versionChoice.sendFromDetails")
            } footer: { Text(choice.message) }
        }
    }
}
