import SwiftUI

/// Reusable icon-button treatment (GRE-371): a rounded hover background + a pressed state so icon-only
/// controls give visual feedback (Gmail-style). Pair with `.help("…")` on the Button for the tooltip.
/// A `ButtonStyle` struct can't hold `@State`, so `makeBody` delegates to a small stateful view that
/// tracks hover. Disabled buttons dim and get no hover fill.
struct IconButtonStyle: ButtonStyle {
    var palette: Palette

    func makeBody(configuration: Configuration) -> some View {
        IconButtonContent(configuration: configuration, palette: palette)
    }

    private struct IconButtonContent: View {
        let configuration: Configuration
        let palette: Palette
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle((isEnabled ? palette.text : palette.textMuted).color)
                .opacity(isEnabled ? 1 : 0.55)
                .padding(Space.s2)
                .background(RoundedRectangle(cornerRadius: 6).fill(fill))
                .contentShape(RoundedRectangle(cornerRadius: 6))
                .onHover { hovering = isEnabled && $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
                .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
        }

        private var fill: Color {
            guard isEnabled else { return .clear }
            if configuration.isPressed { return palette.accentTint.color }   // click: subtle accent
            if hovering { return palette.hover.color }                        // hover: subtle neutral
            return .clear
        }
    }
}
