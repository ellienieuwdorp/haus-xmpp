import MessagingCore
import OMEMO
import SwiftUI

// A device of someone verified is off the newer list, by a fault or on purpose: sending waits or goes on with older encryption.
struct VersionChoice: Equatable {
    static let wait = "Wait", send = "Send Anyway", symbol = "lock.trianglebadge.exclamationmark"
    static let missing = "Newer encryption missing"

    let title: String
    let message: String

    init?(_ overview: EncryptionOverview?, account: String, name: String) {
        // A device waiting for approval comes first.
        guard let overview, overview.needsVersionChoice, !overview.needsTrust else { return nil }
        let whose = overview.withheldDevices.contains { $0.jid != account } ? name : "your other device"
        title = "Newer encryption is missing for \(whose)"
        message = "Your messages wait on this \(ThisDevice.noun). It may come back by itself, or a server may be hiding it. "
            + "Older encryption still hides messages, but servers can see reactions, receipts and unsends."
    }
}

extension AppModel {
    func versionChoice(in chatID: String) -> VersionChoice? {
        guard !isGroup(chatID), !isMessageRequest(chatID) else { return nil }
        return VersionChoice(shownOverview(for: chatID), account: accountID, name: chatName(for: chatID))
    }

    func useOlderEncryption(in chatID: String) async {
        guard hasTransportOwnership, transportWanted, !quiescing, let encryption = engine.encryption else { return }
        engine.activeOperations += 1
        defer { engine.activeOperations -= 1 }
        let account = accountID, token = engine.generation
        do { try await encryption.useOlderEncryption(account: account, peer: chatID) } catch {
            if engine.generation == token { self.error = "Could not change the encryption of this chat. Try again." }
            return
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
                Button(VersionChoice.send) { Task { await model.useOlderEncryption(in: chatID) } }
                    .listRowButton()
                    .accessibilityIdentifier("versionChoice.sendFromDetails")
            } footer: { Text(choice.message) }
        }
    }
}
