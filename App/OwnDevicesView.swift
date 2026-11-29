import SwiftUI
import OMEMO
import XMPPProtocol

struct OwnIdentity: Equatable {
    let profile: XMPPOMEMOProfile
    let deviceID: UInt32
    let fingerprint: String
}

// The account's own OMEMO devices outside any chat. A decision applies to every record of the device's fingerprint,
// as the review does, so every chat and version reads it.
struct OwnDevicesView: View {
    @Bindable var model: AppModel
    @State private var reviewing = false
    @State private var selected: OwnDeviceCandidate?
    @State private var identities: [OwnIdentity] = []

    private var others: [OwnDeviceCandidate] { OwnDeviceReview.entries(model.ownDevices) }

    var body: some View {
        GroupedList {
            Section("This \(ThisDevice.noun)") {
                if identities.isEmpty {
                    Text(AppModel.ownDevicesPending).foregroundStyle(.secondary)
                }
                ForEach(identities, id: \.profile) { identity in
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent("Device \(String(identity.deviceID))", value: identity.profile.label)
                        FingerprintGrid(value: identity.fingerprint, font: .system(.footnote, design: .monospaced))
                    }
                    .padding(.vertical, 4)
                }
            }
            if !model.ownDeviceReview.isEmpty {
                Section {
                    Button(model.ownDeviceReview.count == 1 ? "Review 1 device…" : "Review \(model.ownDeviceReview.count) devices…") { reviewing = true }
                        .listRowButton()
                        .accessibilityIdentifier("reviewOwnDevices")
                }
            }
            Section("Other devices") {
                if others.isEmpty {
                    Text(identities.isEmpty ? AppModel.ownDevicesPending : "No other devices found").foregroundStyle(.secondary)
                }
                ForEach(others) { entry in
                    Button { selected = entry } label: { DeviceRow(device: Self.shown(entry)) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("ownDevice.\(entry.deviceID)")
                }
            }
        }
        // On iOS 27 the automatic edge has its own look instead of resolving to soft.
        .scrollEdgeEffectStyle(.soft, for: .top)
        // Again once the connection is ready: setup may create the identity after the page opened.
        .task(id: "\(model.accountID)|\(model.session.isReady)") {
            let account = model.accountID
            if let loaded = await model.ownIdentity(), model.accountID == account { identities = loaded }
        }
        .navigationTitle("Your Devices")
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .barTrailing) {
                Button("Refresh devices", systemImage: "arrow.clockwise") { model.refreshOwnDevices() }
                    .labelStyle(.iconOnly).disabled(!model.session.isReady)
            }
        }
        .sheet(isPresented: $reviewing) {
            OwnDeviceReviewSheet(model: model)
                .macSheetSize(width: 480, height: 520)
                .themedRoot()
        }
        .sheet(item: $selected) { entry in
            DeviceFingerprintSheet(model: model, chatID: model.accountID, device: Self.shown(entry), name: nil, allowsMaintenance: true,
                                   versions: entry.versions, rejectionMessage: OwnDeviceReview.rejectionMessage) { trust in
                selected = nil
                Task { await model.decideOwnDevice(entry, trust: trust) }
            }
            .themedRoot()
        }
    }

    // The record whose state the row shows: one still waiting for a decision wins over one already decided.
    private static func shown(_ entry: OwnDeviceCandidate) -> EncryptionDevice {
        entry.records.first { $0.active && $0.trust == .undecided } ?? entry.records.first(where: \.active) ?? entry.records[0]
    }
}

extension AppModel {
    static let ownDevicesPending = "They appear after this account connects."
}
