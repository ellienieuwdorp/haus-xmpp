import SwiftUI

// Stand-ins for the pin picker, the limit alert and the Pinned Chats settings route, with the signatures the dock
// calls; the real ones replace this file.
extension SettingsPage {
    static var pinnedChats: SettingsPage { .appearance }
}

extension AppModel {
    func openSettings(_ page: SettingsPage) {}
}

struct PinChatPicker: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel) { self.model = model }

    var body: some View {
        NavigationStack {
            List(ChatListOrder.unpinned(model.chats)) { chat in
                Button(chat.displayTitle) { Task { _ = await model.pin(chat.id); dismiss() } }
            }
            .navigationTitle("Pin a Chat")
        }
    }
}

struct PinLimitAlert: ViewModifier {
    @Binding var isPresented: Bool
    let model: AppModel

    func body(content: Content) -> some View {
        content.alert("You can pin up to 9 chats", isPresented: $isPresented) {
            Button("Manage Pinned Chats") { model.openSettings(.pinnedChats) }
            Button("OK", role: .cancel) { isPresented = false }
        } message: {
            Text("Unpin one to make room.")
        }
    }
}

extension View {
    func pinLimitAlert(isPresented: Binding<Bool>, model: AppModel) -> some View {
        modifier(PinLimitAlert(isPresented: isPresented, model: model))
    }
}
