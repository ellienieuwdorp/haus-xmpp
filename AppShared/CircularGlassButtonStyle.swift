import SwiftUI

// A fixed circle keeps the symbol's layout independent of button state; the hit target is at least 44 pt. Disabled is
// plain glass with a tertiary symbol at full opacity: a faded accent circle reads as a broken control.
struct CircularGlassButtonStyle: ButtonStyle {
    let diameter: CGFloat
    var tinted = true
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearance) private var appearance

    func makeBody(configuration: Configuration) -> some View {
        let theme = appearance.accent
        let symbol: AnyShapeStyle = !isEnabled ? AnyShapeStyle(.tertiary)
            : tinted ? AnyShapeStyle(Color(platform: theme.bubbleText)) : AnyShapeStyle(Color(platform: theme.tint))
        let glass: Glass = !isEnabled ? .regular : tinted ? .regular.tint(Color(platform: theme.bubble)).interactive() : .regular.interactive()
        configuration.label
            .foregroundStyle(symbol)
            .frame(width: diameter, height: diameter, alignment: .center)
            .glassEffect(glass, in: Circle())
            .frame(width: max(diameter, 44), height: max(diameter, 44))
            .contentShape(Circle())
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}
