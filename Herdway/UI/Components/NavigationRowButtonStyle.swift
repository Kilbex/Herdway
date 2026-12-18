import SwiftUI

/// Crisp 120ms pointer feedback for navigation rows: keeps labels completely still and preserves native keyboard focus rings.
struct NavigationRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    private struct Row: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorSchemeContrast) private var contrast
        @State private var hovered = false

        var body: some View {
            let responding = isEnabled && (hovered || configuration.isPressed)
            let shape = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
            configuration.label
                .background {
                    shape.fill(Color.primary.opacity(responding ? (configuration.isPressed ? 0.08 : 0.04) : 0))
                }
                .overlay {
                    if contrast == .increased && responding {
                        shape.strokeBorder(HerdwayTheme.accent, lineWidth: 1.5).allowsHitTesting(false)
                    }
                }
                .animation(.easeOut(duration: 0.12), value: responding)
                .onHover { hovered = $0 }
        }
    }
}
