import SwiftUI

struct ConversationTrust {
    // No pill is drawn for `pending` (its height is kept), so "not known yet" never reads as "off".
    enum Level { case verified, encrypted, review, pending, thisDevice, other }
    let level: Level
    let subtitle: String

    var needsReview: Bool { level == .review }
    var icon: String {
        switch level {
        case .verified, .encrypted, .pending: "lock"
        case .thisDevice: NoteToSelf.thisDeviceSymbol
        case .review: "exclamationmark.shield"
        case .other: "lock.open"
        }
    }
    var color: Color {
        switch level {
        case .verified: .green
        case .encrypted: .secondary
        case .review: .orange
        case .pending, .thisDevice, .other: .secondary
        }
    }
    var pill: String {
        switch level {
        case .verified: "Encrypted · Verified"
        case .encrypted: "Encrypted"
        case .review: "Needs review"
        case .pending, .thisDevice, .other: subtitle
        }
    }
}

extension ConversationTrust {
    init(_ encryption: ChatCapabilities.Encryption, isGroup: Bool, members: Int) {
        switch encryption {
        case .pending:
            self.init(level: .pending, subtitle: "")
        case .needsReview:
            self.init(level: .review, subtitle: isGroup ? "Devices need review" : "New device needs review")
        case .unavailable(let reason):
            self.init(level: .other, subtitle: reason)
        case .thisDeviceOnly:
            self.init(level: .thisDevice, subtitle: NoteToSelf.thisDeviceOnly)
        case .encrypted(let verified):
            if isGroup { self.init(level: verified ? .verified : .encrypted, subtitle: "\(members) members · Encrypted") }
            else { self.init(level: verified ? .verified : .encrypted, subtitle: verified ? "Encrypted · Verified" : "Encrypted") }
        }
    }
}

struct TrustPill: View {
    let text: String
    let systemImage: String
    let color: Color

    var body: some View {
        // Label's default icon gap reads as two separate things at footnote size.
        HStack(spacing: 3) { Image(systemName: systemImage); Text(text) }
            .accessibilityElement(children: .combine)
            .imageScale(.small)
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .frame(minHeight: 26)
            .foregroundStyle(color)
            .background(color.opacity(0.14), in: Capsule())
    }
}
