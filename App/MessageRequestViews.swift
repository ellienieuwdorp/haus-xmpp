import SwiftUI

// In the composer's place until the user decides; only Accept lets anything reach the sender.
struct MessageRequestBar: View {
    @Bindable var model: AppModel
    let chatID: String
    let name: String
    @State private var blocking: BlockRequest?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let buttons = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        VStack(spacing: 10) {
            Text("\(name) wants to message you.").font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
            buttons {
                button("Block", role: .destructive) { blocking = BlockRequest(kind: .block, chatID: chatID, name: name) }
                    .tint(.red)
                    .disabled(!model.blockingAvailability.isAvailable)
                    .accessibilityIdentifier("blockRequest")
                button("Decline") { Task { await model.declineRequest(chatID) } }
                    .accessibilityIdentifier("declineRequest")
                button("Accept") { Task { await model.acceptRequest(chatID) } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("acceptRequest")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
        }
        .padding(14)
        .frame(maxWidth: 440)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("messageRequestBar")
        .blockConfirmation(model: model, request: $blocking)
    }

    private func button(_ title: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Text(title).frame(maxWidth: .infinity, minHeight: 30)
        }
    }
}
