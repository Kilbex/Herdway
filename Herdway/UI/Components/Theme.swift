import SwiftUI
import AppKit

// Keep body copy in the system text face. Reserve the serif for the greeting.
extension Font {
    static let herdwayDisplay = Font.system(size: 32, weight: .semibold)
    static let herdwayPageTitle = Font.system(size: 24, weight: .bold)
    static let herdwayMetric = Font.system(size: 22, weight: .semibold)
    static let herdwaySectionTitle = Font.system(size: 15, weight: .semibold)
    static let herdwayMono = Font.system(size: 11.5, weight: .medium, design: .monospaced)
    static let herdwayEyebrow = Font.system(size: 12, weight: .semibold)
}

enum Metrics {
    /// Unified leading and trailing page gutter (`pageGutter()`).
    static let pagePadding: CGFloat = 24
    /// AppKit inset-style table cell inset from its scroll view's leading edge (`PageGutterTests` invariant).
    static let nativeTableTextInset: CGFloat = 16
    /// Container inset so a native `Table`'s first column aligns to `pagePadding` (`tableGutter()`).
    static let tableInset: CGFloat = pagePadding - nativeTableTextInset
    static let sectionSpacing: CGFloat = 20
    static let cardSpacing: CGFloat = 12
    static let cardPadding: CGFloat = 16
    /// Outer surface radius.
    static let cardRadius: CGFloat = 14
    /// Nested tile / recessed well radius.
    static let tileRadius: CGFloat = 10
    /// Controls, toolbar pills, keycaps, search fields, sidebar rows.
    static let controlRadius: CGFloat = 8
    /// Maximum readable canvas width before centering.
    static let readableWidth: CGFloat = 1280
}

extension Color {
    /// A sRGB color from a 24-bit hex literal.
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }

    /// Appearance-resolved color for custom instruments; semantic tokens live in `Assets.xcassets` with all 4 variants.
    init(light: UInt32, dark: UInt32) {
        let l = NSColor(Color(hex: light)), d = NSColor(Color(hex: dark))
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? d : l
        })
    }
}

/// The symbol carries meaning without relying on the color of its background.
struct IconTile: View {
    let symbol: String
    var tint: Color = .accentColor
    var size: CGFloat = 32
    /// Inactive items use the secondary label color.
    var muted = false

    @Environment(\.colorSchemeContrast) private var contrast

    private var resolvedTint: Color {
        if muted { return Color.secondary }
        return tint == .accentColor ? HerdwayTheme.accentText : tint
    }

    var body: some View {
        let radius = max(Metrics.controlRadius, (size * 0.24).rounded())
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let fillOpacity: Double = muted ? 0.08 : (contrast == .increased ? 0.16 : 0.11)
        let strokeOpacity: Double = contrast == .increased ? 0.65 : 0
        Image(systemName: symbol)
            .font(.system(size: size * 0.49, weight: .medium))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(muted ? Color.secondary : resolvedTint)
            .frame(width: size, height: size)
            .background(resolvedTint.opacity(fillOpacity), in: shape)
            .overlay {
                shape.strokeBorder(resolvedTint.opacity(strokeOpacity), lineWidth: contrast == .increased ? 1.25 : 0.75)
            }
            .accessibilityHidden(true)
    }
}

struct Eyebrow: View {
    let text: String
    var tint: Color = HerdwayTheme.accentText

    private var resolvedInk: Color {
        tint == .accentColor ? HerdwayTheme.accentText : tint
    }

    var body: some View {
        Text(text)
            .font(.herdwayEyebrow)
            .foregroundStyle(resolvedInk)
            .lineLimit(1)
    }
}

// MARK: - Grouped content

extension View {
    /// Top-level group.
    func herdwayCard(radius: CGFloat = Metrics.cardRadius, padding: CGFloat? = Metrics.cardPadding) -> some View {
        self.padding(padding ?? 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(WorkspaceSurface(radius: radius))
    }

    /// Nested evidence, excerpts and supporting lists.
    func herdwayWell(radius: CGFloat = Metrics.tileRadius, padding: CGFloat = 12) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HerdwayTheme.inset, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(HerdwayTheme.border.opacity(0.8), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
    }
}

/// Heading for a group of cards sitting directly on the canvas.
struct SectionHeading<Accessory: View>: View {
    let title: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var tint: Color = HerdwayTheme.accentText
    @ViewBuilder var accessory: () -> Accessory

    private var resolvedTint: Color {
        tint == .accentColor ? HerdwayTheme.accentText : tint
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(resolvedTint)
                    .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 4 }
            }
            Text(HerdwayL10n.string(title)).font(.herdwaySectionTitle).tracking(-0.15)
            if let subtitle {
                Text(HerdwayL10n.string(subtitle)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            accessory()
        }
        .accessibilityElement(children: .contain)
    }
}

extension SectionHeading where Accessory == EmptyView {
    init(title: String, subtitle: String? = nil, symbol: String? = nil, tint: Color = HerdwayTheme.accentText) {
        self.init(title: title, subtitle: subtitle, symbol: symbol, tint: tint) { EmptyView() }
    }
}
