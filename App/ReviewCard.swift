import MessagingCore
import SwiftUI

// A question above the chats or over the messages of one. Solid, since whatever scrolls under glass decides its contrast.
struct ReviewCard: View {
    struct Action {
        let title: String
        let identifier: String
        let perform: () -> Void
    }

    let symbol: String
    var tint = Color.orange
    let title: String
    let message: String
    let primary: Action
    var secondary: Action?

    // The system's secondary label is under 4.5:1 on a light surface.
    private static let messageColor = Color.primary.opacity(0.72)

    #if os(iOS)
    // The button style adds 14 pt around a label, which makes 44.
    private static let buttonPadding: CGFloat = 4, labelHeight: CGFloat = 30, padding: CGFloat = 14, cornerRadius: CGFloat = 26
    #else
    private static let buttonPadding: CGFloat = 0, labelHeight: CGFloat = 0, padding: CGFloat = 12, cornerRadius: CGFloat = 16
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 18, weight: .semibold)).foregroundStyle(tint)
                    .frame(width: 36, height: 36).background(tint.opacity(0.15), in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.subheadline.weight(.semibold))
                    Text(message).font(.footnote).foregroundStyle(Self.messageColor)
                }
                #if os(macOS)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                #endif
            }
            HStack(spacing: 8) {
                button(primary).filledActionStyle()
                if let secondary { button(secondary).buttonStyle(.bordered).tint(.primary) }
            }
            .buttonBorderShape(.capsule)
        }
        .padding(Self.padding)
        .background(Color.secondaryGroupedBackground, in: shape)
        .overlay { shape.strokeBorder(.separator, lineWidth: 0.5) }
        .accessibilityElement(children: .contain)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous) }

    private func button(_ action: Action) -> some View {
        Button(action: action.perform) { Text(action.title).padding(.vertical, Self.buttonPadding).frame(maxWidth: .infinity, minHeight: Self.labelHeight) }
            .accessibilityIdentifier(action.identifier)
    }
}

struct ReviewCardRow: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 8, trailing: 12))
        #else
        content
            .selectionDisabled()
            .listRowSeparator(.hidden)
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
        #endif
    }
}

struct ArchiveConsentCard: View {
    let model: AppModel

    var body: some View {
        ReviewCard(symbol: "tray.full", title: ArchiveConsentCopy.title(domain: model.accountDomain), message: model.archiveConsentMessage,
                   primary: .init(title: "Keep", identifier: "archiveConsent.keep") { answer(true) },
                   secondary: .init(title: "Don’t Keep", identifier: "archiveConsent.decline") { answer(false) })
            .disabled(model.archiveConsent.pending != nil)
            .accessibilityIdentifier("archiveConsent.card")
    }

    private func answer(_ keeps: Bool) { Task { await model.keepMessagesOnServer(keeps) } }
}

struct AccountNoticesSection: View {
    let model: AppModel
    @State private var confirming = false

    var body: some View {
        let notices = model.accountNotices
        if !notices.isEmpty || model.archiveChoice != nil {
            Section {
                ForEach(notices, id: \.self) { notice in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityHidden(true)
                        Text(notice.text(domain: model.accountDomain)).font(.subheadline)
                    }
                }
                if let keeps = model.archiveChoice {
                    Toggle("Keep all messages on server", isOn: Binding(get: { keeps }, set: { on in
                        if on { confirming = true } else { Task { await model.keepMessagesOnServer(false) } }
                    }))
                    .confirmationDialog(ArchiveConsentCopy.title(domain: model.accountDomain), isPresented: $confirming, titleVisibility: .visible) {
                        Button("Keep") { Task { await model.keepMessagesOnServer(true) } }
                    } message: { Text(model.archiveConsentMessage) }
                    .disabled(model.archiveConsent.pending != nil || !(model.isDemo || model.session.receives))
                    .accessibilityIdentifier("keepMessagesOnServer")
                }
            }
        }
    }
}
