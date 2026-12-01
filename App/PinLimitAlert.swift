import MessageStore
import SwiftUI

// Pinning past `PinLimit.max` from anywhere. The Mac has no Pinned Chats page, so it offers OK alone.
struct PinLimitAlert: ViewModifier {
    @Binding var isPresented: Bool
    let model: AppModel
    // Runs before Settings opens, so a sheet that showed the alert can leave first.
    var onManage: () -> Void = {}

    func body(content: Content) -> some View {
        content.alert("You can pin up to \(PinLimit.max) chats", isPresented: $isPresented) {
            #if os(iOS)
            Button("Manage Pinned Chats", role: .confirm) {
                onManage()
                model.openSettings(.pinnedChats)
            }
            #endif
            Button("OK", role: .cancel) {}
        } message: {
            Text("Unpin one to make room.")
        }
    }
}

extension View {
    func pinLimitAlert(isPresented: Binding<Bool>, model: AppModel, onManage: @escaping () -> Void = {}) -> some View {
        modifier(PinLimitAlert(isPresented: isPresented, model: model, onManage: onManage))
    }
}
