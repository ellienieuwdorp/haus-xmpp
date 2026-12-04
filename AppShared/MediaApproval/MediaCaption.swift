import SwiftUI
import UIKit

struct MediaCaption: View {
    @Bindable var model: MediaApprovalModel
    @Binding var typing: Bool
    @State private var touched: (text: String, at: Date)?

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            CaptionField(text: $model.caption, focused: $typing, placeholder: model.request.captionPlaceholder)
                .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 2)
                .frame(minHeight: 44)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            Button(action: send) { Image(systemName: "arrow.up").font(.system(size: 18, weight: .bold)) }
                .buttonStyle(CircularGlassButtonStyle(diameter: 44))
                .accessibilityLabel("Send").accessibilityIdentifier("approvalSend")
                .background(TouchDownProbe { touched = (model.caption, .now) }.accessibilityHidden(true))
        }
        .padding(.horizontal, 12)
    }

    // The tap on Send can accept a correction nobody picked; what was typed goes out.
    private func send() {
        if let touched, Date.now.timeIntervalSince(touched.at) < 2, let typed = TypedText.uncorrected(typed: touched.text, current: model.caption) {
            model.caption = typed
        }
        touched = nil
        typing = false
        model.send()
    }
}

// A text view of its own, since SwiftUI's hands an inline suggestion nobody accepted over as typed text.
private struct CaptionField: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let placeholder: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> CaptionTextView {
        let view = CaptionTextView()
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: CaptionTextView, context: Context) {
        context.coordinator.parent = self
        if view.text != text { view.text = text }
        view.placeholder.text = placeholder
        view.accessibilityLabel = placeholder
        view.refresh()
        if !focused, view.isFirstResponder { Task { @MainActor in _ = view.resignFirstResponder() } }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: CaptionTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 200
        return CGSize(width: width, height: uiView.height(for: width))
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CaptionField

        init(_ parent: CaptionField) { self.parent = parent }

        func textViewDidChange(_ view: UITextView) {
            parent.text = view.text
            (view as? CaptionTextView)?.refresh()
        }

        func textViewDidBeginEditing(_ textView: UITextView) { parent.focused = true }
        func textViewDidEndEditing(_ textView: UITextView) { parent.focused = false }
    }
}

private final class CaptionTextView: UITextView {
    let placeholder = UILabel()
    private static let lines: CGFloat = 5

    init() {
        super.init(frame: .zero, textContainer: nil)
        backgroundColor = .clear
        textColor = .white
        font = .preferredFont(forTextStyle: .body)
        adjustsFontForContentSizeCategory = true
        inlinePredictionType = .no
        textContainerInset = UIEdgeInsets(top: 9, left: 0, bottom: 9, right: 0)
        textContainer.lineFragmentPadding = 0
        accessibilityIdentifier = "approvalCaption"
        placeholder.font = font
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.textColor = UIColor.white.withAlphaComponent(0.7)
        placeholder.isAccessibilityElement = false
        addSubview(placeholder)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refresh() {
        placeholder.isHidden = !text.isEmpty
        invalidateIntrinsicContentSize()
    }

    func height(for width: CGFloat) -> CGFloat {
        let most = (font?.lineHeight ?? 20) * Self.lines + textContainerInset.top + textContainerInset.bottom
        return min(ceil(sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height), ceil(most))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeholder.frame = CGRect(x: 0, y: textContainerInset.top, width: bounds.width, height: placeholder.intrinsicContentSize.height)
    }
}
