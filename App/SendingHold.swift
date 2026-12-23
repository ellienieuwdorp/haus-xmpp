import OMEMO
import SwiftUI

extension AppModel {
    // Why messages of this chat wait without anything for the user to decide.
    func sendingHold(in chatID: String) -> String? {
        guard !isDemo, !composerless(chatID) else { return nil }
        if let group = groupChats[chatID] { return group.withoutKeys.isEmpty ? nil : missingKeys(of: group.withoutKeys) }
        guard let wait = encryptionAttention.waits[chatID] else { return nil }
        return wait == .listUnanswered(isOwn: false) ? "Messages wait until \(chatName(for: chatID))’s server answers." : wait.errorDescription
    }

    func missingKeys(of members: [String]) -> String {
        let names = members.map { $0 == accountID ? "one of your other devices" : chatName(for: $0) }
        return "Messages wait until \(names.formatted(.list(type: .and))) can receive encrypted group messages."
    }
}

// Under the banners, in the same bar.
struct SendingHoldBar<Banners: View>: View {
    let model: AppModel
    let chatID: String
    let banners: Banners

    var body: some View {
        VStack(spacing: 0) {
            banners
            if let hold = model.sendingHold(in: chatID) {
                SendingHoldNotice(text: hold)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .padding(.horizontal, 8).padding(.vertical, 4)
            }
        }
    }
}

struct SendingHoldNotice: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "clock")
            .font(.footnote).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("sendingHold")
    }
}
