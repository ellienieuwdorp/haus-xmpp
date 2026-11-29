import SwiftUI

struct MacSettingsView: View {
    enum Pane: String { case general, notifications, privacy, appearance, about }

    @Bindable var model: AppModel
    @State private var pane = Pane.general

    var body: some View {
        if model.transferState != .none {
            ContentUnavailableView("Moving to another install", systemImage: "shippingbox",
                                   description: Text("Finish the transfer in the main window."))
                .frame(width: 560, height: 320)
        } else {
            tabs
        }
    }

    private var tabs: some View {
        // Each pane has its own height, as Mac settings windows resize between panes: long panes scroll, short ones
        // end with their content.
        TabView(selection: $pane) {
            Tab("General", systemImage: "gearshape", value: .general) {
                page(height: 280) {
                    GroupedList {
                        MacLoginItemSection()
                        PreviousVersionBackupSection(model: model)
                    }
                    .navigationTitle("General")
                }
            }
            if model.showsNotificationSettings {
                Tab("Notifications", systemImage: "bell.badge", value: .notifications) {
                    page(height: 400) { NotificationSettingsView(model: model) }
                }
            }
            Tab("Privacy", systemImage: "hand.raised", value: .privacy) {
                page(height: 560) { PrivacySettingsView(model: model) }
            }
            Tab("Appearance", systemImage: "paintpalette", value: .appearance) {
                page(height: 400) { AppearanceView() }
            }
            Tab("About", systemImage: "info.circle", value: .about) {
                page(height: 560) { AboutView(includesContactSupport: true) }
            }
        }
        .toggleStyle(.switch)
        // Signing out hides the Notifications pane; the window must not stay on a pane that is gone.
        .onChange(of: model.showsNotificationSettings) { _, shown in if !shown, pane == .notifications { pane = .general } }
        #if DEBUG
        .background(MacUnobtrusive.Anchor())
        .onAppear { if let value = MacDebugHooks.value(after: "-haus-settings"), let pane = Pane(rawValue: value) { self.pane = pane } }
        .onChange(of: MacDebugHooks.tour.settingsPane, initial: true) { _, pane in if let pane { self.pane = pane } }
        #endif
    }

    private func page(height: CGFloat, @ViewBuilder content: () -> some View) -> some View {
        NavigationStack {
            content().settingsDestinations(model: model) {}
        }
        .labelStyle(.listRow)
        .frame(width: 560, height: height)
    }
}

// 12 points between icon and title, as the iPhone's rows space them; the Mac's list label sets the tiles flush.
struct ListRowLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.icon
            configuration.title
        }
    }
}

extension LabelStyle where Self == ListRowLabelStyle {
    static var listRow: ListRowLabelStyle { ListRowLabelStyle() }
}
