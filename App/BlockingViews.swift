import SwiftUI
import XMPPProtocol

extension View {
    // Nothing reaches the server until a button is chosen.
    func blockConfirmation(model: AppModel, request: Binding<BlockRequest?>) -> some View {
        modifier(BlockConfirmation(model: model, request: request))
    }
}

private struct BlockConfirmation: ViewModifier {
    let model: AppModel
    @Binding var request: BlockRequest?

    private var title: String {
        guard let request else { return "" }
        switch request.kind {
        case .block: return BlockingCopy.blockTitle(request.name)
        case .report: return BlockingCopy.reportTitle(request.name, message: request.messageID != nil)
        }
    }

    func body(content: Content) -> some View {
        content.confirmationDialog(title, isPresented: Binding(get: { request != nil }, set: { if !$0 { request = nil } }),
                                   titleVisibility: .visible, presenting: request) { request in
            switch request.kind {
            case .block:
                Button("Block", role: .destructive) { Task { await block(request) } }
            case .report:
                Button("Report Spam", role: .destructive) { Task { await block(request, report: .spam) } }
                Button("Report Abuse", role: .destructive) { Task { await block(request, report: .abuse) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            switch request.kind {
            case .block:
                Text(BlockingCopy.blockMessage(request.name, domain: model.accountDomain))
            case .report:
                Text(BlockingCopy.reportMessage(request.name, domain: model.accountDomain,
                                                quotesMessage: request.messageID != nil && (model.blockingSupport.archive || model.isDemo),
                                                serverHandlesReports: model.blockingSupport.reporting || model.isDemo))
            }
        }
    }

    // The sample conversations keep their blocks in memory only, so they keep no dates either.
    private func block(_ request: BlockRequest, report: XMPPReportReason? = nil) async {
        let account = model.accountID
        guard await model.block(request.chatID, report: report, messageID: report == nil ? nil : request.messageID),
              !model.isDemo, model.accountID == account else { return }
        BlockedAddresses.recordBlocked(request.chatID, at: .now, accountID: account, defaults: model.sessionDefaults)
    }
}

// Without XEP-0191 or a connection the actions stay disabled with the reason below them.
struct ChatBlockingSection: View {
    @Bindable var model: AppModel
    let chatID: String
    let name: String
    @State private var blocking: BlockRequest?
    @State private var reporting: BlockRequest?

    var body: some View {
        let availability = model.blockingAvailability
        Section {
            Group {
                if model.isBlocked(chatID) {
                    // An entry for the whole domain blocks the chat too; unblocking the chat lifts what blocks it.
                    action("Unblock \(name)", role: nil) {
                        Task { for entry in model.blockEntries(for: chatID) { await model.unblock(entry) } }
                    }
                    .accessibilityIdentifier("unblockContact")
                } else {
                    action("Block \(name)", role: .destructive) {
                        blocking = BlockRequest(kind: .block, chatID: chatID, name: name)
                    }
                    .accessibilityIdentifier("blockContact")
                    .blockConfirmation(model: model, request: $blocking)
                    action("Report \(name)", role: .destructive) {
                        reporting = BlockRequest(kind: .report, chatID: chatID, name: name)
                    }
                    .accessibilityIdentifier("reportContact")
                    .blockConfirmation(model: model, request: $reporting)
                }
            }
            .disabled(!availability.isAvailable)
            // Its own row, so the reason stays readable while the actions above it are dimmed.
            if let reason = availability.reason {
                Text(reason).font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("blockingUnavailable")
            }
        }
    }

    private func action(_ title: String, role: ButtonRole?, perform: @escaping () -> Void) -> some View {
        Button(role: role, action: perform) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        #if os(macOS)
        .buttonStyle(.borderless)
        #endif
        .foregroundStyle(role == .destructive ? AnyShapeStyle(.red) : AnyShapeStyle(.tint))
    }
}

// Sending would be refused by the server anyway.
struct BlockedChatBar: View {
    @Bindable var model: AppModel
    let chatID: String
    let name: String

    var body: some View {
        HStack(spacing: 12) {
            Text("You blocked \(name).").font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            // The label carries the height, so the button's hit target and accessibility frame are 44 pt tall.
            Button {
                Task { for entry in model.blockEntries(for: chatID) { await model.unblock(entry) } }
            } label: {
                Text("Unblock").frame(minHeight: 44).contentShape(Rectangle())
            }
            .font(.subheadline.weight(.semibold))
            .disabled(!model.blockingAvailability.isAvailable)
            .accessibilityIdentifier("unblockFromChat")
        }
        .padding(.leading, 16).padding(.trailing, 12)
        .frame(minHeight: 48)
        .glassEffect(.regular, in: Capsule())
        .accessibilityElement(children: .contain)
    }
}

struct BlockedContactsView: View {
    @Bindable var model: AppModel
    @State private var dates: [String: Date] = [:]

    private var entries: [String] { BlockedAddresses.ordered(model.blocklist.addresses, dates: dates) }

    var body: some View {
        List {
            if let reason = model.blockingAvailability.reason, !entries.isEmpty {
                Section { Text(reason).foregroundStyle(.secondary) }
            }
            Section {
                ForEach(entries, id: \.self) { address in
                    let name = model.chatName(for: address)
                    HStack(spacing: 12) {
                        ChatAvatar(key: address, name: name, image: model.avatar(for: address), size: 36)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(name).lineLimit(1)
                            Text(address).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            if let date = dates[address] {
                                Text("Blocked on \(date.formatted(date: .abbreviated, time: .omitted))").font(.footnote).foregroundStyle(.secondary)
                                    .accessibilityLabel("Blocked on \(date.formatted(date: .long, time: .omitted))")
                            }
                        }
                        .accessibilityElement(children: .combine)
                        Spacer(minLength: 8)
                        Button("Unblock") { Task { await model.unblock(address) } }
                            .buttonStyle(.borderless)
                            .frame(minHeight: 44)
                            .disabled(!model.blockingAvailability.isAvailable)
                            .accessibilityLabel("Unblock \(name)")
                    }
                }
            }
        }
        .groupedListStyle()
        .overlay {
            if entries.isEmpty { ContentUnavailableView("No Blocked Contacts", systemImage: "hand.raised") }
        }
        .navigationTitle("Blocked")
        .toolbarTitleDisplayMode(.inline)
        // The Mac's Settings window may show this list while a chat is blocked or unblocked.
        .onChange(of: model.blocklist, initial: true) { _, _ in loadDates() }
    }

    private func loadDates() {
        dates = model.isDemo ? [:] : BlockedAddresses.blockDates(accountID: model.accountID, defaults: model.sessionDefaults)
    }
}
