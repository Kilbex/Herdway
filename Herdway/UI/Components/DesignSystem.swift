import SwiftUI

// Named colors carry separate values for light, dark and increased contrast.
extension HerdwayTheme {
    static let accentText = Color("AccentText")
    static let signal = Color("BrandSignal")
    static let surfaceHover = Color("SurfaceHover")
    static let inkPrimary = Color(light: 0x24232B, dark: 0xF8F5ED)
    static let inkSecondary = Color(light: 0x56535B, dark: 0xB8B6C1)
    static let inkTertiary = Color(light: 0x6E6B71, dark: 0xAAA6AE)
    static let caution = Color("ToneCaution")
    static let critical = Color("ToneCritical")
    static let info = Color("ToneInfo")
    static let positive = Color("TonePositive")
    static let violet = Color("ToneViolet")
}

extension Color {
    static var accentText: Color { HerdwayTheme.accentText }
    static var signal: Color { HerdwayTheme.signal }
    static var caution: Color { HerdwayTheme.caution }
    static var critical: Color { HerdwayTheme.critical }
    static var info: Color { HerdwayTheme.info }
    static var positive: Color { HerdwayTheme.positive }
    static var violet: Color { HerdwayTheme.violet }
}

extension ShapeStyle where Self == Color {
    static var accentText: Color { HerdwayTheme.accentText }
    static var signal: Color { HerdwayTheme.signal }
    static var caution: Color { HerdwayTheme.caution }
    static var critical: Color { HerdwayTheme.critical }
    static var info: Color { HerdwayTheme.info }
    static var positive: Color { HerdwayTheme.positive }
    static var violet: Color { HerdwayTheme.violet }
}

// MARK: - Inline links

/// An inline text action in Herdway's action color (`HerdwayTheme.accentText`), underlined under the pointer.
struct InlineLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { LinkBody(configuration: configuration) }

    private struct LinkBody: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false

        var body: some View {
            configuration.label
                .foregroundStyle(isEnabled ? HerdwayTheme.accentText : Color.secondary)
                .underline((hovered || configuration.isPressed) && isEnabled)
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
                .herdwayLinkPointer(enabled: isEnabled)
        }
    }
}

extension ButtonStyle where Self == InlineLinkButtonStyle {
    static var inlineLink: InlineLinkButtonStyle { InlineLinkButtonStyle() }
}

// MARK: - Agents, at the size of a table cell

/// Large avatars use a square tile. Small stacked avatars keep a round keyline where they overlap.
struct AgentMonogram: View {
    let agent: AgentKind
    var size: CGFloat = 19
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let radius = size < 26 ? size / 2 : size * 0.28
        let tile = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Text(agent.compactLabel)
            .font(.system(size: size * 0.43, weight: .semibold))
            .foregroundStyle(Color.primary.opacity(0.92))
            .frame(width: size, height: size)
            .background(agent.tint.opacity(0.18), in: tile)
            .background(HerdwayTheme.surface, in: tile)
            .overlay {
                tile.strokeBorder(contrast == .increased ? HerdwayTheme.inkSecondary :
                                    size < 26 ? HerdwayTheme.surface : agent.tint.opacity(0.18),
                                  lineWidth: size < 26 ? 1.1 : 0.75)
            }
            .accessibilityLabel(agent.displayName)
    }
}

/// Several agents as an overlapping row of monograms.
struct AgentStack: View {
    let agents: [AgentKind]
    var size: CGFloat = 19

    nonisolated static func ordered(_ agents: [AgentKind]) -> [AgentKind] {
        Array(Set(agents)).sorted { $0.rawValue < $1.rawValue }
    }

    nonisolated static func overlap(size: CGFloat) -> CGFloat { max(2, size * 0.14) }

    nonisolated static func width(count: Int, size: CGFloat = 19) -> CGFloat {
        count > 0 ? size * CGFloat(count) - overlap(size: size) * CGFloat(count - 1) : 0
    }

    nonisolated static let columnWidth: CGFloat = (width(count: AgentKind.allCases.count) + 2).rounded(.up)

    var body: some View {
        let ordered = Self.ordered(agents)
        HStack(spacing: -Self.overlap(size: size)) {
            ForEach(Array(ordered.enumerated()), id: \.element) { index, agent in
                AgentMonogram(agent: agent, size: size)
                    .zIndex(Double(ordered.count - index))
            }
        }
        .help(ordered.map(\.displayName).joined(separator: ", "))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ordered.map(\.displayName).joined(separator: ", "))
    }
}

// MARK: - A grid with no orphans

/// Cards in as few rows as fit, spread evenly over those rows with uniform row heights.
struct BalancedGrid: Layout {
    var minimumItemWidth: CGFloat
    var spacing: CGFloat = Metrics.cardSpacing
    var maxColumns: Int = .max

    nonisolated static func columns(count: Int, width: CGFloat, minimumItemWidth: CGFloat, spacing: CGFloat,
                                    maxColumns: Int = .max) -> Int {
        guard count > 0 else { return 1 }
        let usable = width.isFinite ? max(0, width) : CGFloat(count) * (minimumItemWidth + spacing)
        let fit = max(1, Int(((usable + spacing) / (minimumItemWidth + spacing)).rounded(.down)))
        let most = max(1, min(fit, maxColumns, count))
        let rows = (count + most - 1) / most
        return (count + rows - 1) / rows
    }

    private struct Arrangement {
        var columns: Int
        var itemWidth: CGFloat
        var rowHeights: [CGFloat]
    }

    private func arrange(width: CGFloat?, subviews: Subviews) -> Arrangement {
        let count = subviews.count
        let available = width.flatMap { $0.isFinite ? $0 : nil }
            ?? CGFloat(count) * minimumItemWidth + CGFloat(max(0, count - 1)) * spacing
        let columns = Self.columns(count: count, width: available, minimumItemWidth: minimumItemWidth,
                                   spacing: spacing, maxColumns: maxColumns)
        let itemWidth = max(0, (available - CGFloat(columns - 1) * spacing) / CGFloat(columns))
        var heights: [CGFloat] = []
        var index = 0
        while index < count {
            let row = subviews[index..<min(count, index + columns)]
            heights.append(row.map { $0.sizeThatFits(ProposedViewSize(width: itemWidth, height: nil)).height }.max() ?? 0)
            index += columns
        }
        return Arrangement(columns: columns, itemWidth: itemWidth, rowHeights: heights)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let a = arrange(width: proposal.width, subviews: subviews)
        let height = a.rowHeights.reduce(0, +) + CGFloat(max(0, a.rowHeights.count - 1)) * spacing
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? CGFloat(a.columns) * a.itemWidth + CGFloat(a.columns - 1) * spacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let a = arrange(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for (row, height) in a.rowHeights.enumerated() {
            for column in 0..<a.columns {
                let index = row * a.columns + column
                guard index < subviews.count else { break }
                let x = bounds.minX + CGFloat(column) * (a.itemWidth + spacing)
                subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                                      proposal: ProposedViewSize(width: a.itemWidth, height: height))
            }
            y += height + spacing
        }
    }
}

// MARK: - Chips in rows

/// Wrapping horizontal flow layout for legends, badges, and filter bars.
struct FlowRow: Layout {
    var spacing: CGFloat = 6
    var rowSpacing: CGFloat = 6

    private func frames(width: CGFloat, subviews: Subviews) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            if width.isFinite, size.width > width {
                size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            }
            if x > 0, width.isFinite, x + size.width > width {
                x = 0
                y += rowHeight + rowSpacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            widest = max(widest, x + size.width)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (frames, CGSize(width: widest, height: frames.isEmpty ? 0 : y + rowHeight))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let laid = frames(width: width, subviews: subviews)
        return CGSize(width: width.isFinite ? width : laid.size.width, height: laid.size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let laid = frames(width: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, laid.frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }
}

// MARK: - Provenance marks

/// Diagonal hatching over a light wash of `color`: the fill for a quantity Herdway estimated.
struct EstimateHatch: View {
    var color: Color
    var phase: CGFloat = 0
    var spacing: CGFloat = 5
    var lineWidth: CGFloat = 1.5

    var body: some View {
        ZStack {
            Rectangle().fill(color.opacity(0.24))
            HatchLines(spacing: spacing, phase: phase).stroke(color, lineWidth: lineWidth)
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

struct HatchLines: Shape {
    var spacing: CGFloat = 5
    var phase: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard spacing > 0, rect.width > 0, rect.height > 0 else { return path }
        var x = rect.minX - phase.truncatingRemainder(dividingBy: spacing) - (rect.height / spacing).rounded(.up) * spacing
        while x <= rect.maxX {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += spacing
        }
        return path
    }
}

// MARK: - Figures in a sentence

/// Sets numeric figures in a prose sentence in semibold tabular digits so the eye lands on measurements first.
enum FigureEmphasis {
    private static let pattern = try! NSRegularExpression(
        pattern: #"(?<![\w.\-/])\$?\d(?:[\d,]*\d)?(?:\.\d+)?(?:\s?%|[KMB](?![A-Za-z])|\s?(?:ms|min|s|h|d|m)(?![A-Za-z]))?(?![\w\-])"#)

    static func ranges(in text: String) -> [Range<String.Index>] {
        pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text) }
    }

    static func attributed(_ text: String, font: Font = .callout) -> AttributedString {
        var out = AttributedString()
        var cursor = text.startIndex
        for range in ranges(in: text) {
            if cursor < range.lowerBound { out += AttributedString(String(text[cursor..<range.lowerBound])) }
            var figure = AttributedString(String(text[range]))
            figure.font = font.weight(.semibold).monospacedDigit()
            out += figure
            cursor = range.upperBound
        }
        if cursor < text.endIndex { out += AttributedString(String(text[cursor...])) }
        return out
    }
}

// MARK: - Scan progress

/// Step-filled progress ring driven by completed `ScanPhase` entries (zero continuous timer).
struct ScanProgressRing: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func landed(_ phases: [ScanPhase: PhaseProgress]) -> Int {
        phases.values.filter { progress in
            switch progress.state {
            case .done, .skipped: true
            case .pending, .running: false
            }
        }.count
    }

    var body: some View {
        let total = ScanPhase.allCases.count
        let landed = Self.landed(model.phases)
        let fraction = Double(landed) / Double(max(1, total))
        ZStack {
            Circle().stroke(Color.primary.opacity(0.12), lineWidth: 2.25)
            Circle().trim(from: 0, to: max(0.05, fraction))
                .stroke(HerdwayTheme.accentText, style: StrokeStyle(lineWidth: 2.25, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0), value: fraction)
        }
        .frame(width: 15, height: 15)
        .padding(.horizontal, 4)
        .accessibilityHidden(true)
    }
}

// MARK: - Status

/// Static precision beacon with a subtle 22% halo ring — zero idle timers or pulsing CPU cost.
struct StatusLight: View {
    let color: Color
    var size: CGFloat = 7

    var body: some View {
        Circle().fill(color)
            .frame(width: size, height: size)
            .background { Circle().fill(color.opacity(0.22)).frame(width: size * 2, height: size * 2) }
            .frame(width: size * 2, height: size * 2)
            .accessibilityHidden(true)
    }
}
