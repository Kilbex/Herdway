import SwiftUI

// MARK: - Studio Micro-Motion (Zero Idle CPU, Strict Reduce Motion)

/// Crisp zero-bounce arrival for cards and sections. Instant under Reduce Motion and inside tests.
struct Reveal: ViewModifier {
    let order: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = HerdwayApp.isHostingTests

    func body(content: Content) -> some View {
        content
            .opacity(shown || reduceMotion ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 6)
            .onAppear {
                guard !shown else { return }
                if reduceMotion { shown = true; return }
                withAnimation(.snappy(duration: 0.28, extraBounce: 0).delay(Double(min(order, 8)) * 0.03)) {
                    shown = true
                }
            }
    }
}

extension View {
    func reveal(_ order: Int) -> some View { modifier(Reveal(order: order)) }
}

// MARK: - Restrained Studio Hover Card

/// Crisp 120ms hover accent border and whisper-subtle surface shift — zero blurry glow or wobble.
struct HoverCard: ViewModifier {
    var tint: Color = .accentColor
    var radius: CGFloat = Metrics.cardRadius
    var wash: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false

    private var resolvedTint: Color {
        tint == .accentColor ? HerdwayTheme.accentText : tint
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                if wash && contrast != .increased {
                    shape.fill(LinearGradient(colors: [resolvedTint.opacity(0.06), .clear], startPoint: .top, endPoint: .center))
                        .allowsHitTesting(false)
                }
            }
            .modifier(WorkspaceSurface(radius: radius))
            .overlay {
                shape.strokeBorder(resolvedTint.opacity(hovered ? (contrast == .increased ? 0.9 : 0.36) : 0),
                                   lineWidth: contrast == .increased ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
            .onHover { hovered = $0 }
    }
}

extension View {
    func hoverCard(tint: Color = .accentColor, radius: CGFloat = Metrics.cardRadius, wash: Bool = false) -> some View {
        modifier(HoverCard(tint: tint, radius: radius, wash: wash))
    }
}

// MARK: - Confirmation Spark

/// One-shot confirmation spark when a user-applied fix produces a verified improvement.
/// Disabled under Reduce Motion and inside tests; zero idle cost.
struct Celebration<Trigger: Equatable>: ViewModifier {
    let trigger: Trigger
    var onAppear = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var burst = 0
    @State private var live = false

    private static var colors: [Color] {
        [HerdwayTheme.accent, HerdwayTheme.accentText, HerdwayTheme.signal, HerdwayTheme.positive, HerdwayTheme.violet]
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                if live {
                    ZStack {
                        ForEach(0..<12, id: \.self) { i in
                            let angle = Double(i) / 12 * 2 * .pi + Double(burst) * 0.37
                            let distance = 34 + Double((i * 7) % 5) * 8
                            Image(systemName: i.isMultiple(of: 3) ? "sparkle" : "circle.fill")
                                .font(.system(size: i.isMultiple(of: 3) ? 10 : 4.5, weight: .bold))
                                .foregroundStyle(Self.colors[i % Self.colors.count])
                                .modifier(Spark(angle: angle, distance: distance))
                        }
                    }
                    .id(burst)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.identity)
                }
            }
            .onChange(of: trigger) { fire() }
            .onAppear { if onAppear { fire() } }
    }

    private func fire() {
        guard !reduceMotion, !HerdwayApp.isHostingTests else { return }
        burst += 1
        let current = burst
        live = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            if burst == current { live = false }
        }
    }

    private struct Spark: ViewModifier {
        let angle: Double
        let distance: Double
        @State private var out = false
        func body(content: Content) -> some View {
            content
                .offset(x: out ? cos(angle) * distance : 0, y: out ? sin(angle) * distance : 0)
                .scaleEffect(out ? 0.5 : 1.1)
                .opacity(out ? 0 : 1)
                .onAppear { withAnimation(.easeOut(duration: 0.7)) { out = true } }
        }
    }
}

extension View {
    func celebrates<T: Equatable>(_ trigger: T, onAppear: Bool = false) -> some View {
        modifier(Celebration(trigger: trigger, onAppear: onAppear))
    }
}
