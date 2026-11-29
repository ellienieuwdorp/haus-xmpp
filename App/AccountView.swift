import OMEMO
import SwiftUI

// One header for the Settings row, the Account page and the Mac's account sheet.
struct AccountSummary: View {
    let model: AppModel
    // A row that opens sign-in names the action; the Account page's header names the state.
    var invitesSignIn = false

    private var localPart: String { model.accountID.split(separator: "@").first.map(String.init) ?? "" }
    private var domain: String { model.accountID.split(separator: "@").dropFirst().first.map(String.init) ?? "" }

    private var status: (color: Color, text: String) {
        switch model.session {
        case .ready: (.green, "Connected · \(domain)")
        case .connecting, .connected: (.orange, model.session.label)
        case .needsAttention: (.red, model.session.label)
        case .offline: (.gray, model.session.label)
        }
    }

    // The sample account's ID is a bare domain, which would read as the name and the address both.
    private var lines: (title: String, subtitle: String?, showsStatus: Bool) {
        if model.isDemo { return ("Sample conversations", "Stored on this \(ThisDevice.noun); nothing is sent", false) }
        if model.accountID.isEmpty { return invitesSignIn ? ("Sign in", "Use your XMPP address", false) : ("Not signed in", nil, false) }
        return (localPart, model.accountID, true)
    }

    var body: some View {
        let lines = lines
        HStack(spacing: 14) {
            ChatAvatar(key: model.accountID, name: localPart, image: model.avatars[model.accountID], size: AccountSummaryMetrics.avatar)
            VStack(alignment: .leading, spacing: 2) {
                Text(lines.title).font(.title3.weight(.bold))
                if let subtitle = lines.subtitle {
                    // An address keeps its domain in view; a sentence wraps.
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(lines.showsStatus ? 1 : nil).truncationMode(.middle)
                }
                if lines.showsStatus {
                    HStack(spacing: 6) {
                        Circle().fill(status.color).frame(width: 8, height: 8)
                        Text(status.text)
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private enum AccountSummaryMetrics {
    #if os(iOS)
    static let avatar: CGFloat = 60
    #else
    static let avatar: CGFloat = 48
    #endif
}

struct AccountView: View {
    @Bindable var model: AppModel
    let signIn: () -> Void
    @State private var confirmingSignOut = false
    @State private var confirmingAnotherAddress = false
    @State private var showingTransfer = false
    @State private var showingRestore = false

    private var signedIn: Bool { !model.accountID.isEmpty && !model.isDemo }
    // Sample data has no encryption store; `-demo-own-device` gives it sample devices to show.
    private var showsDevices: Bool { signedIn || model.isDemo && !model.ownDevices.isEmpty }

    private var devicesValue: String {
        guard model.ownDeviceReview.isEmpty else { return "Review" }
        // This installation and every other device still advertised.
        return String(OwnDeviceReview.entries(model.ownDevices).filter { $0.records.contains(where: \.active) }.count + 1)
    }

    var body: some View {
        if model.transferState != .none {
            ContentUnavailableView("Moving to another install", systemImage: "shippingbox",
                                   description: Text("Finish the transfer in the main window."))
        } else {
            page
        }
    }

    private var page: some View {
        GroupedList {
            Section { AccountSummary(model: model) }
            if showsDevices {
                Section {
                    NavigationLink(value: SettingsPage.devices) {
                        SettingsLinkLabel(title: "Your Devices", value: devicesValue, valueColor: model.ownDeviceReview.isEmpty ? nil : .orange,
                                          systemName: "lock.shield.fill", color: .green)
                    }
                    .accessibilityIdentifier("yourDevices")
                }
            }
            connectionSection
            transferSection
            signInSection
            // The samples have nothing to sign out of; Sign in leaves them.
            if signedIn {
                Section {
                    Button("Sign out", role: .destructive) { confirmingSignOut = true }
                        .listRowButton()
                        .accessibilityIdentifier("signOut")
                        .confirmationDialog("Sign out?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
                            Button("Sign Out", role: .destructive) { Task { await model.signOut() } }
                            if model.previousVersionBackup != nil {
                                Button("Sign Out and Delete Backup", role: .destructive) {
                                    Task { await model.signOut(); model.deletePreviousVersionBackup() }
                                }
                            }
                        } message: {
                            let kept = "You’ll need your password to sign in again. Messages and keys stay on this \(ThisDevice.noun)."
                            if model.previousVersionBackup != nil {
                                Text(kept + " The backup of the previous version’s data stays too, until you delete it; "
                                     + "restoring it would sign you back in as you were then.")
                            } else {
                                Text(kept)
                            }
                        }
                }
            }
        }
        .navigationTitle("Account")
        .inlineNavigationTitle()
        .sheet(isPresented: $showingTransfer) { TransferIntroView(model: model).macSheetSize(width: 460, height: 480).themedRoot() }
        .sheet(isPresented: $showingRestore) { RestoreTransferView(model: model).themedRoot() }
    }

    @ViewBuilder private var connectionSection: some View {
        if model.session.isConnected {
            Section {
                Button("Disconnect") { Task { await model.disconnect() } }
                    .foregroundStyle(.primary)
                    .listRowButton()
            }
        } else if signedIn, model.userWantsOffline {
            Section {
                Button("Connect") { model.reconnect() }
                    .foregroundStyle(.primary)
                    .listRowButton()
                    .accessibilityIdentifier("reconnect")
            }
        } else if signedIn, !model.session.isConnecting {
            // A first sign-in that never connected leaves no saved password to retry with; the same address keeps
            // the account's data.
            Section {
                Button("Sign in again…", action: signIn)
                    .foregroundStyle(.primary)
                    .listRowButton()
                    .accessibilityIdentifier("signInAgain")
            }
        }
    }

    @ViewBuilder private var transferSection: some View {
        if model.canTransfer {
            Section {
                Button("Transfer to another app or device…") { showingTransfer = true }
                    .foregroundStyle(.primary)
                    .listRowButton()
                    .accessibilityIdentifier("transferAccount")
            }
        }
    }

    @ViewBuilder private var signInSection: some View {
        if signedIn {
            Section {
                Button("Sign in with another address…") { confirmingAnotherAddress = true }
                    .foregroundStyle(.primary)
                    .listRowButton()
                    .accessibilityIdentifier("signInAnotherAddress")
                    .confirmationDialog("Sign in with another address?", isPresented: $confirmingAnotherAddress, titleVisibility: .visible) {
                        Button("Sign Out and Continue", role: .destructive) { signInElsewhere() }
                    } message: {
                        Text("This signs you out of \(model.accountID). Messages and keys stay on this \(ThisDevice.noun).")
                    }
            }
        } else {
            Section {
                Button("Sign in", action: signIn)
                    .foregroundStyle(.primary)
                    .listRowButton()
                    .accessibilityIdentifier("accountSignIn")
                if model.canRestoreTransfer {
                    Button("Restore from a transfer…") { showingRestore = true }
                        .foregroundStyle(.primary)
                        .listRowButton()
                        .accessibilityIdentifier("restoreTransferRow")
                }
            }
        }
    }

    private func signInElsewhere() {
        let account = model.accountID
        Task {
            await model.signOut()
            // Another sign-in or a restore may have replaced the account meanwhile.
            guard !account.isEmpty, model.accountID.isEmpty else { return }
            signIn()
        }
    }
}
