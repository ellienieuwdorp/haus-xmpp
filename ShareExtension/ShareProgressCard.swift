import SwiftUI

// Over the approval from Send until the sheet closes. It stays, with each chat's result, when something needs the user.
struct ShareProgressCard: View {
    let model: ShareModel
    let close: () -> Void

    private var needsUser: Bool { model.phase == .finished && !model.isSent }

    var body: some View {
        VStack(spacing: 16) {
            if needsUser { results } else { progress }
        }
        .padding(20)
        .frame(maxWidth: 420)
        .background(Color.secondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .padding(12)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var progress: some View {
        if model.isPreparing {
            let stage = model.preparing?.shown ?? AttachmentStage(.checking)
            AttachmentStageProgress(stage: stage, position: model.position(of: stage), width: nil)
                .accessibilityIdentifier("shareStage")
        } else if let upload = model.uploading, !model.isSent {
            AttachmentStageProgress(stage: upload, position: model.uploadPosition, width: nil)
                .accessibilityIdentifier("shareStage")
        } else {
            Text(model.isSent ? "Sent" : "Sending…").font(.headline)
            ProgressView(value: model.isSent ? 1 : model.progress).accessibilityLabel("Sending")
        }
        // Once queued it goes out from the app too, so closing loses nothing.
        Button(model.isPreparing ? "Cancel" : "Close") { if model.isPreparing { model.stopPreparing() } else { close() } }
            .cardActionStyle(prominent: false)
            .keyboardShortcut(.cancelAction)
            .disabled(model.isSent)
            .accessibilityIdentifier("shareStop")
    }

    @ViewBuilder private var results: some View {
        ViewThatFits(in: .vertical) {
            rows
            ScrollView { rows }
        }
        Button("Done", action: close)
            .cardActionStyle(prominent: true)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("shareDone")
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.selectedChats) { chat in
                ShareResultRow(chat: chat, delivery: model.deliveries[chat.id] ?? .queued, reason: model.failureReasons[chat.id])
            }
            if let note = model.outcomeNote { Text(note).font(.footnote).foregroundStyle(.secondary).padding(.top, 8) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// Push buttons on the Mac; on the iPhone glass.
private extension View {
    @ViewBuilder func cardActionStyle(prominent: Bool) -> some View {
        #if os(iOS)
        if prominent { buttonStyle(.glassProminent).controlSize(.large) } else { buttonStyle(.glass).controlSize(.large) }
        #else
        if prominent { buttonStyle(.borderedProminent).controlSize(.large) } else { buttonStyle(.bordered).controlSize(.large) }
        #endif
    }
}

private struct ShareResultRow: View {
    let chat: ShareRules.Chat
    let delivery: ShareModel.Delivery
    let reason: String?

    private var status: String { [ShareCopy.delivery(delivery), reason].compactMap(\.self).joined(separator: ". ") }

    var body: some View {
        HStack(spacing: 12) {
            icon.font(.title3).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(chat.displayTitle).lineLimit(1)
                Text(status).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 52)
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("shareResult.\(chat.id)")
        .accessibilityLabel(chat.displayTitle)
        .accessibilityValue(status)
    }

    @ViewBuilder private var icon: some View {
        switch delivery {
        case .sending: ProgressView()
        case .sent: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .queued: Image(systemName: "clock").foregroundStyle(.secondary)
        case .failed, .incomplete: Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
        }
    }
}
