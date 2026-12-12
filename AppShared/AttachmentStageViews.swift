import SwiftUI

// A stage over a bar, or beside a spinner while it cannot be measured. VoiceOver hears the percent as the value, read
// when asked rather than on every step.
struct AttachmentStageProgress: View {
    let stage: AttachmentStage
    var position: String?
    // The bar's width; nil fills what the line has.
    var width: CGFloat? = 200

    var body: some View {
        VStack(spacing: 10) {
            if let fraction = stage.fraction {
                text
                ProgressView(value: fraction).frame(width: width).frame(maxWidth: width == nil ? .infinity : nil)
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    text
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([stage.accessibilityLabel, position].compactMap(\.self).joined(separator: ", "))
        .accessibilityValue(stage.accessibilityValue)
    }

    private var text: some View {
        VStack(spacing: 2) {
            Text(stage.text).font(.headline).monospacedDigit()
            if let position { Text(position).font(.subheadline).foregroundStyle(.secondary) }
        }
    }
}
