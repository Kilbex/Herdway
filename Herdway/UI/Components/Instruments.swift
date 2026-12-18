import SwiftUI

// MARK: - Precision Meter Bar

/// Proportional instrument bar with recessed track and clean semantic fill.
struct MeterBar: View {
    let value: Double
    var tint: Color = .accentColor
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            let v = value.isFinite ? min(max(value, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(HerdwayTheme.inset)
                Capsule()
                    .fill(tint)
                    .frame(width: v > 0 ? max(height, v * geo.size.width) : 0)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

// MARK: - MCPTare Schema Tare Bar

/// Compact fixed-width proportional bar beside `Schema ≈tok` in MCPTare tables:
/// lean emerald (`< 3K`), moderate amber (`3K–10K`), heavy Braun vermilion (`>= 10K`).
/// Zero `GeometryReader` inside table cells for flicker-free native AppKit scrolling.
struct SchemaTareBar: View {
    enum Tier: Sendable, Hashable {
        case lean, moderate, heavy

        var tint: Color {
            switch self {
            case .lean: HerdwayTheme.positive
            case .moderate: HerdwayTheme.caution
            case .heavy: HerdwayTheme.signal
            }
        }

        var label: String {
            switch self {
            case .lean: "Lean tare"
            case .moderate: "Moderate tare"
            case .heavy: "Heavy tare"
            }
        }
    }

    let tokens: Int
    var maxTokens: Int = 20_000
    var width: CGFloat = 64
    var height: CGFloat = 5

    nonisolated static func tier(for tokens: Int) -> Tier {
        if tokens >= 10_000 { return .heavy }
        if tokens >= 3_000 { return .moderate }
        return .lean
    }

    var body: some View {
        let clamped = max(0, tokens)
        let ratio = maxTokens > 0 ? min(1, Double(clamped) / Double(maxTokens)) : 0
        let fillWidth = clamped > 0 ? max(height, CGFloat(ratio) * width) : 0
        let tier = Self.tier(for: clamped)
        ZStack(alignment: .leading) {
            Capsule().fill(HerdwayTheme.inset)
            Capsule()
                .fill(tier.tint)
                .frame(width: fillWidth, height: height)
        }
        .frame(width: width, height: height)
        .accessibilityHidden(true)
    }
}

// MARK: - Segmented Studio Tabs

/// Concentric 6pt studio tab rail with crisp zero-bounce selection slide and tabular count badges.
struct SegmentedTabBar<Tab: Hashable & Identifiable>: View {
    let tabs: [Tab]
    @Binding var selection: Tab
    let title: (Tab) -> String
    let symbol: (Tab) -> String
    var count: (Tab) -> Int? = { _ in nil }
    var help: (Tab) -> String = { _ in "" }
    @Namespace private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let railShape = RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
        let pillShape = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                let selected = tab == selection
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0)) { selection = tab }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: symbol(tab)).font(.system(size: 11.5, weight: .semibold))
                        Text(title(tab)).font(.callout.weight(selected ? .semibold : .medium))
                        if let n = count(tab) {
                            Text(n.formatted())
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 5).padding(.vertical, 1.5)
                                .background(selected ? HerdwayTheme.accent.opacity(0.14) : Color.primary.opacity(0.06), in: Capsule())
                                .contentTransition(.numericText())
                        }
                    }
                    .foregroundStyle(selected ? HerdwayTheme.accentText : Color.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background {
                        if selected {
                            pillShape
                                .fill(HerdwayTheme.surface)
                                .shadow(color: .black.opacity(contrast == .increased ? 0 : 0.08), radius: 2, y: 1)
                                .overlay {
                                    pillShape.strokeBorder(contrast == .increased ? HerdwayTheme.accent : HerdwayTheme.border,
                                                           lineWidth: contrast == .increased ? 1.5 : 0.75)
                                }
                                .matchedGeometryEffect(id: "selection", in: namespace)
                        }
                    }
                    .contentShape(pillShape)
                }
                .buttonStyle(.plain)
                .help(help(tab))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityValue(count(tab).map { Format.count($0, "item") } ?? "")
            }
        }
        .padding(3)
        .background(HerdwayTheme.inset, in: railShape)
        .overlay { railShape.strokeBorder(HerdwayTheme.border.opacity(0.8), lineWidth: 0.75) }
        .fixedSize()
    }
}

// MARK: - Studio Filter Chip Menu

/// Crisp 6pt studio filter pill that opens a menu; highlights in AA+ cobalt ink when active.
struct ChipMenu<Value: Hashable, Content: View>: View {
    let placeholder: String
    let symbol: String
    @Binding var selection: Value?
    let label: (Value) -> String
    @ViewBuilder var content: () -> Content

    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let active = selection != nil
        let shape = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
        Menu {
            Button(placeholder) { selection = nil }
            Divider()
            content()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                Text(selection.map(label) ?? placeholder).font(.callout.weight(active ? .semibold : .regular))
                Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold)).opacity(0.65)
            }
            .foregroundStyle(active ? HerdwayTheme.accentText : Color.primary.opacity(0.84))
            .padding(.horizontal, 10).padding(.vertical, 5.5)
            .background(active ? HerdwayTheme.accent.opacity(0.10) : HerdwayTheme.surface, in: shape)
            .overlay {
                shape.strokeBorder(active ? HerdwayTheme.accent.opacity(contrast == .increased ? 0.9 : 0.35) : HerdwayTheme.border,
                                   lineWidth: contrast == .increased ? 1.25 : 0.85)
            }
            .contentShape(shape)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(placeholder)
        .accessibilityValue(selection.map(label) ?? "All")
    }
}
