import SwiftUI

struct ChatReviewCard: View {
    let model: AppModel
    let chatID: String
    let title: String
    let review: () -> Void
    let later: () -> Void

    var body: some View {
        if let choice = model.versionChoice(in: chatID) {
            ReviewCard(symbol: VersionChoice.symbol, title: choice.title, message: choice.message,
                       primary: .init(title: VersionChoice.wait, identifier: "versionChoice.wait", perform: later),
                       secondary: .init(title: VersionChoice.send, identifier: "versionChoice.send") {
                           Task { await model.useOlderEncryption(in: chatID, choice) }
                       })
                .accessibilityIdentifier("versionChoice.card")
        } else { deviceReview }
    }

    private var deviceReview: some View {
        // With no send waiting, only reading waits: the messages came from a device in the OMEMO version this chat does not
        // send with.
        let sendingWaits = model.encryptionNeedsReview, identityChanged = model.encryptionReviewIdentityChanged, isGroup = model.isGroup(chatID)
        return ReviewCard(symbol: "exclamationmark.shield",
                          title: ChatDeviceReview.headline(sendingWaits: sendingWaits, isGroup: isGroup, ownDevicesOnly: model.encryptionReviewIsOwnDevice,
                                                           identityChanged: identityChanged, title: title),
                          message: ChatDeviceReview.explanation(sendingWaits: sendingWaits, identityChanged: identityChanged, isGroup: isGroup),
                          primary: .init(title: "Review device", identifier: "deviceReview.open", perform: review),
                          secondary: .init(title: "Later", identifier: "deviceReview.later", perform: later))
            .accessibilityIdentifier("deviceReview.card")
    }
}
