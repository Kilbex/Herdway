import SwiftUI
import Charts

/// Semantic surfaces follow the system appearance, including increased contrast.
enum HerdwayTheme {
    static let canvas = Color("WorkspaceCanvas")
    static let surface = Color("WorkspaceSurface")
    static let inset = Color("WorkspaceInset")
    static let accent = Color.accentColor
    static let border = Color("WorkspaceBorder")
}

/// Borders define groups. Keep the shadow on the background alone so small text stays sharp.
struct WorkspaceSurface: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    var radius: CGFloat = Metrics.cardRadius

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                shape.fill(HerdwayTheme.surface)
                    .shadow(color: .black.opacity(scheme == .light && contrast == .standard ? 0.045 : 0),
                            radius: 2, y: 1)
            }
            .overlay {
                shape.strokeBorder(HerdwayTheme.border, lineWidth: contrast == .increased ? 1.5 : 0.75)
                    .allowsHitTesting(false)
            }
    }
}

/// A precision monospace keycap (`⌘K`, `esc`, `⌘F`).
struct ShortcutKey: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5.5).padding(.vertical, 2)
            .background(HerdwayTheme.surface, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(HerdwayTheme.border, lineWidth: 0.85) }
            .accessibilityHidden(true)
    }
}

/// Shared tab control; each tab remains a keyboard-focusable native button.
struct WorkspaceTab: View {
    let title: String
    let symbol: String
    var count: Int? = nil
    let selected: Bool
    let action: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
                Text(HerdwayL10n.string(title)).fontWeight(selected ? .semibold : .medium)
                if let count {
                    Text(count.formatted())
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                        .background(selected ? HerdwayTheme.accent.opacity(0.14) : Color.primary.opacity(0.06), in: Capsule())
                }
            }
            .font(.callout)
            .foregroundStyle(selected ? HerdwayTheme.accentText : Color.secondary)
            .padding(.horizontal, 11).padding(.vertical, 6.5)
            .background(selected ? HerdwayTheme.surface : Color.clear, in: shape)
            .overlay {
                shape.strokeBorder(selected ? (contrast == .increased ? HerdwayTheme.accent : HerdwayTheme.border) : .clear,
                                   lineWidth: contrast == .increased ? 1.5 : 0.85)
            }
        }
        .buttonStyle(CardButtonStyle(radius: Metrics.controlRadius))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct HerdwayCardStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            configuration.label.font(.herdwaySectionTitle)
            configuration.content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Metrics.cardPadding)
        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
    }
}

/// Restrained 120ms button feedback with optional subtle 0.97 press response (disabled under Reduce Motion).
struct CardButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var tint: Color = .accentColor
    var radius: CGFloat = Metrics.cardRadius
    /// Dense rows keep their reading position; standalone card buttons may opt into subtle press scale.
    var scalesOnPress = false
    func makeBody(configuration: Configuration) -> some View {
        CardButtonBody(configuration: configuration, tint: tint, radius: radius,
                       reduceMotion: reduceMotion, scalesOnPress: scalesOnPress)
    }

    private struct CardButtonBody: View {
        let configuration: ButtonStyle.Configuration
        let tint: Color
        let radius: CGFloat
        let reduceMotion: Bool
        let scalesOnPress: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorSchemeContrast) private var contrast
        @State private var hovered = false

        private var resolvedTint: Color { tint == .accentColor ? HerdwayTheme.accentText : tint }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            let lifted = hovered && isEnabled && !configuration.isPressed
            configuration.label
                .contentShape(shape)
                .background(lifted ? HerdwayTheme.surfaceHover.opacity(0.6) : .clear, in: shape)
                .overlay {
                    shape.strokeBorder(resolvedTint.opacity(lifted ? (contrast == .increased ? 0.9 : 0.28) : 0),
                                       lineWidth: contrast == .increased ? 1.5 : 1)
                        .allowsHitTesting(false)
                }
                .brightness(configuration.isPressed && isEnabled ? -0.025 : 0)
                .scaleEffect(configuration.isPressed && isEnabled && scalesOnPress && !reduceMotion ? 0.97 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: lifted)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
                .onHover { hovered = $0 }
        }
    }
}

struct StatusPill: View {
    let title: String
    var symbol: String = "circle.fill"
    var tint: Color = HerdwayTheme.accentText

    private var resolvedTint: Color { tint == .accentColor ? HerdwayTheme.accentText : tint }

    var body: some View {
        Label(HerdwayL10n.string(title), systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(resolvedTint)
            .padding(.horizontal, 9).padding(.vertical, 4.5)
            .background(resolvedTint.opacity(0.10), in: Capsule())
            .overlay { Capsule().strokeBorder(resolvedTint.opacity(0.24), lineWidth: 0.75) }
    }
}

extension AgentKind {
    /// Colorblind-safe ΔE-verified categorical palette across all 15 pairwise combinations
    /// (Light worst pairwise ΔE 11.8 / adjacent ΔE 21.3; Dark worst pairwise ΔE 17.7 / adjacent ΔE 20.9).
    var tint: Color {
        switch self {
        case .claude: Color(light: 0xE05A2B, dark: 0xF07246)
        case .codex: Color(light: 0x128F5E, dark: 0x2DC486)
        case .cursor: Color(light: 0xD99200, dark: 0xF2B438)
        case .antigravity: Color(light: 0x2464EB, dark: 0x3E7CFA)
        case .opencode: Color(light: 0xD44B84, dark: 0xF279AE)
        case .copilot: Color(light: 0x4331A8, dark: 0xB3A1FF)
        }
    }

    /// High-contrast variant for machined icon wells and badges (4.9:1–8.8:1 Light; luminous Dark ink).
    var tileTint: Color {
        switch self {
        case .claude: Color(light: 0xC4451D, dark: 0xF07246)
        case .codex: Color(light: 0x0E7A4F, dark: 0x2DC486)
        case .cursor: Color(light: 0x9E6400, dark: 0xF2B438)
        case .antigravity: Color(light: 0x194DC2, dark: 0x3E7CFA)
        case .opencode: Color(light: 0xB33267, dark: 0xF279AE)
        case .copilot: Color(light: 0x4733B3, dark: 0xB3A1FF)
        }
    }
}

extension FindingSeverity {
    var color: Color {
        switch self {
        case .info: .secondary
        case .low: .info
        case .medium: .caution
        case .high: .critical
        case .critical: .violet
        }
    }
    var symbol: String {
        switch self {
        case .info: "info.circle"
        case .low: "exclamationmark.circle"
        case .medium: "exclamationmark.triangle"
        case .high: "exclamationmark.octagon"
        case .critical: "xmark.octagon.fill"
        }
    }
}

extension ContextCategory {
    /// One colour per part of the startup context, in the order the bar stacks them.
    ///
    /// The vendor's two parts are neutral on purpose — they are the part of the context that is not yours — and the
    /// eight that are yours take the reference categorical steps in their validated order, so neighbours in the bar
    /// stay apart (worst ΔE 9.1 light, 8.4 dark under colour-blind simulation). The system colours these replace
    /// put teal beside mint and indigo beside blue, which in a 14 pt bar were one colour.
    var color: Color {
        switch self {
        case .systemPrompt: Color(light: 0x8F98A8, dark: 0x636C7E)
        case .builtinTools: Color(light: 0xB8C0CE, dark: 0x464E5E)
        case .instructions: Color(light: 0x2464EB, dark: 0x3E7CFA)
        case .rules: Color(light: 0xD99200, dark: 0xF2B438)
        case .memory: Color(light: 0x128F5E, dark: 0x2DC486)
        case .skills: Color(light: 0x5B3CC4, dark: 0xA592FF)
        case .agents: Color(light: 0xD44B84, dark: 0xF279AE)
        case .mcpTools: Color(light: 0xC43B16, dark: 0xFF7652)
        case .hooks: Color(light: 0x1C649E, dark: 0x62B5F5)
        case .plugins: Color(light: 0xC42B34, dark: 0xFF6B78)
        }
    }
}

/// An agent's name as a chip: its colour on the chip and its dot, the name itself in text ink.
struct AgentBadge: View {
    let agent: AgentKind
    var compact = false
    /// The width of a table column that holds one badge ("OpenCode" fits cleanly within 82pt).
    nonisolated static let columnWidth: CGFloat = 82
    var body: some View {
        HStack(spacing: 4) {
            if !compact { Circle().fill(agent.tint).frame(width: 6, height: 6) }
            Text(compact ? agent.compactLabel : agent.shortName)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.86))
        }
        .padding(.horizontal, compact ? 5 : 7).padding(.vertical, 2)
        .background(agent.tint.opacity(0.12), in: Capsule())
        .overlay { Capsule().strokeBorder(agent.tint.opacity(0.24), lineWidth: 0.75) }
        .help(agent.displayName)
    }
}

/// Several agents in the space of one: the overlapping monogram stack (`AgentStack`), so a table column holds
/// five agents without clipping any of them.
struct AgentBadges: View {
    let agents: [AgentKind]
    var body: some View { AgentStack(agents: agents) }
}

struct SeverityBadge: View {
    let severity: FindingSeverity
    var body: some View {
        Label(severity.label, systemImage: severity.symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(severity.color)
            .labelStyle(.titleAndIcon)
    }
}

struct StatTile: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    let value: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var tint: Color = .accentColor
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                if let symbol { IconTile(symbol: symbol, tint: tint, size: 26) }
                Text(title).font(.callout.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
            }
            // A number that lands, landing: tabular digits roll cleanly without overshoot.
            Text(value).font(Font.herdwayMetric.monospacedDigit()).tracking(-0.4).lineLimit(1).minimumScaleFactor(0.65)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0), value: value)
            if let subtitle {
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading).help(subtitle)
            }
        }
        .padding(14)
        // The row's height, not its own: `BalancedGrid` offers every tile in a row the tallest one's.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
        .accessibilityElement(children: .combine)
    }
}

struct UsageBar: View {
    let value: Double   // 0..1
    var tint: Color = .accentColor
    /// Re-colour the bar red/orange above 85 %/60 % regardless of `tint`. Off for a bar whose colour already
    /// carries a meaning the caller worked out — a quota window coloured by the vendor's own severity, where
    /// a bar that turned red on its own would be Herdway contradicting the vendor about its own limit.
    var autoWarn = true
    var body: some View {
        // A NaN width is not a layout SwiftUI can resolve, and a zero denominator upstream produces one.
        let v = value.isFinite ? Swift.min(Swift.max(value, 0), 1) : 0
        let fill = autoWarn ? (v > 0.85 ? Color.critical : v > 0.6 ? Color.caution : tint) : tint
        MeterBar(value: v, tint: fill, height: 7)
    }
}

struct KeyValue: View {
    let key: String
    let value: String
    var mono = false
    init(_ key: String, _ value: String, mono: Bool = false) { self.key = key; self.value = value; self.mono = mono }
    var body: some View {
        LabeledContent(HerdwayL10n.string(key)) {
            Text(value).font(mono ? .caption.monospaced() : .callout).textSelection(.enabled).multilineTextAlignment(.trailing).lineLimit(4)
        }
    }
}

struct PathLink: View {
    @EnvironmentObject private var model: AppModel
    let path: String
    var body: some View {
        HStack(spacing: 4) {
            // Not selectable. A selectable `Text` answers a right-click with AppKit's own text menu — Cut, Paste,
            // Font, Spelling — over a path nobody can edit, and it took the click before the menu below could.
            // Copy Path in that menu copies the whole path, where a selection copied the `~` form on screen.
            Text(FS.abbreviate(path)).font(.caption.monospaced()).lineLimit(2).truncationMode(.middle)
            Button { model.reveal(path) } label: { Image(systemName: "magnifyingglass.circle") }.buttonStyle(.plain).help("Reveal in Finder").accessibilityLabel("Reveal in Finder")
            Button { model.openInEditor(path) } label: { Image(systemName: "square.and.pencil") }.buttonStyle(.plain).help("Open in editor").accessibilityLabel("Open in editor")
        }
        .contentShape(Rectangle())
        .contextMenu { FinderMenuItems(location: DiskLocation(kind: .item, path: path)) }
    }
}

/// Lightweight Markdown preview (headings, paragraphs, code) good enough for SKILL.md and agent prompts.
struct MarkdownPreview: View {
    let text: String
    var preparedBlocks: [Block]? = nil
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(Array((preparedBlocks ?? blocks()).enumerated()), id: \.offset) { _, block in
                    switch block {
                    case .heading(let level, let s): Text(s).font(level == 1 ? .title3.bold() : level == 2 ? .headline : .subheadline.bold()).padding(.top, 4)
                    case .code(let s): Text(s).font(.caption.monospaced()).padding(8).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    case .paragraph(let s):
                        if let a = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) { Text(Self.webLinksOnly(a)).font(.callout).textSelection(.enabled) }
                        else { Text(s).font(.callout).textSelection(.enabled) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    enum Block: Equatable, Sendable { case heading(Int, String), code(String), paragraph(String) }

    func blocks() -> [Block] { Self.blocks(of: text) }

    /// The schemes a link in previewed text may open. What is previewed here is someone else's SKILL.md, agent prompt
    /// or rule, and a click on a link opens it with whatever macOS hands that scheme to: `file:///…/setup.command`
    /// beside the skill runs in Terminal, `file:///…/Some.app` launches. Web and mail links stay links; anything else
    /// is shown as the text it is.
    nonisolated static let openableSchemes: Set<String> = ["http", "https", "mailto"]

    /// `text` with every link whose scheme is not in `openableSchemes` turned back into plain text.
    nonisolated static func webLinksOnly(_ text: AttributedString) -> AttributedString {
        var out = text
        for run in text.runs {
            guard let url = run.link else { continue }
            if !openableSchemes.contains(url.scheme?.lowercased() ?? "") { out[run.range].link = nil }
        }
        return out
    }

    /// `nonisolated`: a pure function of its argument, which a `View`'s members are not allowed to be called as
    /// off the main actor.
    nonisolated static func blocks(of text: String) -> [Block] {
        var out: [Block] = []
        var para: [String] = []
        var code: [String]? = nil
        func flush() { if !para.isEmpty { out.append(.paragraph(para.joined(separator: "\n"))); para = [] } }
        // Split on the pair as well as on "\n": a CRLF is one `Character` in Swift and is not "\n", so a file
        // written on Windows (or checked out with autocrlf) was a single line — one giant heading if it began
        // with `#`, one paragraph if not, and no code fences either way.
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }).prefix(1500) {
            let line = String(raw)
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                if let c = code { out.append(.code(c.joined(separator: "\n"))); code = nil } else { flush(); code = [] }
                continue
            }
            if code != nil { code?.append(line); continue }
            if line.hasPrefix("#") {
                flush()
                let level = line.prefix(while: { $0 == "#" }).count
                out.append(.heading(min(level, 3), line.drop(while: { $0 == "#" || $0 == " " }).description))
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty { flush() }
            else { para.append(line) }
        }
        flush()
        if let c = code { out.append(.code(c.joined(separator: "\n"))) }
        return out
    }
}

/// The estimate a `Table` is sized by before `tableFitsContent` has read the table AppKit laid out.
enum TableMetrics {
    /// One line of body text in an inset-style row.
    static let defaultRowHeight: CGFloat = 24
    /// The padding the inset style leaves above the first row (and, as `tableFitsContent` draws it, below the last).
    static let insetPadding: CGFloat = 5
    /// AppKit's 28 pt header and the inset style's padding above the first row, and a point to spare: this was 30,
    /// and a table sized to its rows' exact height lost 3 pt of its last row.
    static let headerHeight: CGFloat = 34

    /// The height a `Table` needs for `rows` rows and its header. An empty table still needs its header, so the floor
    /// is one row's worth: a zero here would collapse the table to nothing rather than to a header.
    static func height(rows: Int, rowHeight: CGFloat = defaultRowHeight, headerHeight: CGFloat = TableMetrics.headerHeight) -> CGFloat {
        CGFloat(max(rows, 1)) * rowHeight + headerHeight
    }
}

struct EmptyHint: View {
    let title: String
    let detail: String
    var symbol = "tray"
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var artwork: HerdwayArtwork? = nil

    init(title: String, detail: String, symbol: String = "tray",
         actionTitle: String? = nil, action: (() -> Void)? = nil,
         artwork: HerdwayArtwork? = nil) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.actionTitle = actionTitle
        self.action = action
        self.artwork = artwork
    }

    var body: some View {
        VStack(spacing: 12) {
            if let artwork {
                HerdwayIllustration(artwork: artwork, size: 148)
                    .background {
                        Ellipse().fill(RadialGradient(colors: [HerdwayTheme.accent.opacity(0.08), .clear],
                                                      center: .center, startRadius: 4, endRadius: 84))
                            .frame(width: 176, height: 56).offset(y: 60)
                    }
                    .padding(.bottom, 4)
            } else {
                Image(systemName: symbol).font(.system(size: 24, weight: .medium))
                    .foregroundStyle(HerdwayTheme.accentText)
                    .frame(width: 56, height: 56)
                    .background(HerdwayTheme.surface, in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous).strokeBorder(HerdwayTheme.border) }
                    .padding(.bottom, 4)
                    .accessibilityHidden(true)
            }
            let localizedDetail = HerdwayL10n.string(detail)
            Text(HerdwayL10n.string(title)).font(.system(size: 17, weight: .semibold)).tracking(-0.2).multilineTextAlignment(.center)
            Text(localizedDetail).font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: 380)
                .help(localizedDetail)
            if let actionTitle, let action {
                Button(HerdwayL10n.string(actionTitle), action: action).buttonStyle(.borderedProminent).controlSize(.large)
                    .padding(.top, 4)
            }
        }
        .padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

struct FixButtons: View {
    @EnvironmentObject private var model: AppModel
    let fixes: [FixAction]
    /// The finding these fixes came from, when there is one. It is what tells a fix which number it is about:
    /// a fix knows the file it writes, not the forecast or the server the finding was reporting.
    var finding: DoctorFinding? = nil
    /// Draws the first fix as the card's one primary action ("Next up" in the Doctor).
    var prominentFirst = false
    @State private var applying: String?
    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(fixes.enumerated()), id: \.element.id) { index, fix in
                // Anything that changes local state opens the preview (`ChangePreviewSheet`): the file, the
                // lines, the effect and the way back, before a byte moves. The confirmation dialog this
                // replaced named none of those. Reveal, open and copy still act at once.
                let button = Button(fix.label) {
                    if fix.kind.changesLocalState { model.propose(fix, finding: finding) } else { apply(fix) }
                }
                .controlSize(.small)
                .tint(fix.destructive ? Color.critical : nil)
                .disabled(applying != nil)
                .help(fix.kind.changesLocalState ? "Shows exactly what would change before anything is written" : "")
                if prominentFirst && index == 0 {
                    button.buttonStyle(.borderedProminent)
                } else {
                    button.buttonStyle(.bordered)
                }
            }
            if applying != nil { ProgressView().controlSize(.mini).accessibilityLabel("Applying change") }
        }
    }
    private func apply(_ fix: FixAction) {
        applying = fix.id
        Task { await model.apply(fix, finding: finding); applying = nil }
    }
}

struct DailyTokensChart: View {
    struct Point: Identifiable, Sendable {
        let id: String; let day: Date; let agent: AgentKind; let tokens: Int; let cost: Double
        /// Records that day with no estimate at all — a model outside the price table, or an agent that records no
        /// tokens. `cost` is the sum of the rest, so beside a count of them it is a floor.
        var unpriced = 0

        /// "$12" when every record was priced, "$12+" when some were not, "n/a" when none were. The sum used to be
        /// printed as it stood: a day on an unpriced model read "$0", and a mixed day read a low total as exact.
        static func costText(of points: [Point]) -> String {
            let cost = points.reduce(0) { $0 + $1.cost }, unpriced = points.reduce(0) { $0 + $1.unpriced }
            return unpriced == 0 ? Format.usd(cost) : cost > 0 ? Format.usd(cost) + "+" : "n/a"
        }
        var costText: String { Self.costText(of: [self]) }
    }
    let points: [Point]
    var metric: Metric = .tokens
    /// Where the window every agent still covers begins, when they do not reach back equally far. Bars to the
    /// left of it are one agent's history and not another's, so a total taken across the whole chart is not a
    /// comparison; the rule says where the comparable part starts instead of the chart implying it is all one.
    var boundary: (date: Date, label: String)? = nil
    @State private var selectedDate: Date?
    enum Metric { case tokens, cost }
    private var selectedPoints: [Point] {
        guard let selectedDate else { return [] }
        return points.filter { Calendar.current.isDate($0.day, inSameDayAs: selectedDate) }
    }
    /// The agents that have at least one bar, in the order the bars stack. The legend used to list all six whatever
    /// the chart held, so a Mac with only Claude Code read a key of five colours that appeared nowhere.
    private var presentAgents: [AgentKind] {
        let present = Set(points.map(\.agent))
        return AgentKind.allCases.filter(present.contains)
    }

    private func figure(_ point: Point) -> String {
        metric == .tokens ? Format.tokens(point.tokens) : point.costText
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
        // The key, always: a colour alone never says which agent a bar is. Present agents only.
        HStack(spacing: 14) {
            ForEach(presentAgents) { agent in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(agent.tint).frame(width: 10, height: 10)
                    Text(agent.displayName).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Label("Point at a day to read it", systemImage: "cursorarrow.rays")
                .font(.caption).foregroundStyle(.tertiary)
                .opacity(selectedDate == nil ? 1 : 0)
        }.frame(height: 18)
        Chart {
            ForEach(points) { p in
                BarMark(x: .value("Day", p.day, unit: .day), y: .value(metric == .tokens ? "Tokens" : "USD", metric == .tokens ? Double(p.tokens) : p.cost),
                        width: .ratio(0.62))
                    .foregroundStyle(by: .value("Agent", p.agent.displayName))
                    .cornerRadius(3, style: .continuous)
                    // The day under the pointer stays at full strength and the rest step back, so the bar the
                    // readout is describing is the one the eye is already on.
                    .opacity(selectedDate.map { Calendar.current.isDate(p.day, inSameDayAs: $0) ? 1 : 0.3 } ?? 1)
            }
            if let selectedDate {
                RuleMark(x: .value("Selected day", selectedDate, unit: .day))
                    .foregroundStyle(Color.primary.opacity(0.12))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    // The readout travels with the pointer, above the day it describes, rather than in a row at
                    // the top of the card the eye has to go back to.
                    .annotation(position: .top, alignment: .center, spacing: 6,
                                overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        dayTooltip(selectedDate)
                    }
            }
            if let boundary {
                RuleMark(x: .value("Comparable window", boundary.date))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .foregroundStyle(.secondary)
                    .annotation(position: .top, alignment: .leading, spacing: 2) {
                        Text(boundary.label).font(.caption2).foregroundStyle(.secondary)
                    }
            }
        }
        .chartForegroundStyleScale(domain: AgentKind.allCases.map(\.displayName), range: AgentKind.allCases.map(\.tint))
        // `Color.secondary`, not the hierarchical `.secondary`: inside a chart's axis the hierarchical style resolved
        // against the plot's own foreground in dark mode, and the labels came out in the accent or not at all.
        .chartYAxis {
            AxisMarks { v in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6, dash: [2, 3])).foregroundStyle(Color.primary.opacity(0.14))
                AxisValueLabel { if let d = v.as(Double.self) { Text(metric == .tokens ? Format.tokens(d.clampedInt) : Format.usd(d)).font(.caption2).foregroundStyle(Color.secondary) } }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 7)) { _ in
                AxisValueLabel(format: .dateTime.month(.abbreviated).day(), centered: true).font(.caption2).foregroundStyle(Color.secondary)
            }
        }
        .chartLegend(.hidden)
        .chartXSelection(value: $selectedDate)
        // `chartXSelection` makes the chart keyboard-focusable, and a key window hands initial focus to its
        // first focusable view — this chart, on the Overview — which the ScrollView then scrolls to reveal.
        // One launch in three opened ≈600 pt down with the verdict strip off-screen. Hover selection is the
        // interaction the caption above describes; keyboard focus on the bars was never designed.
        .focusable(false)
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            guard let anchor = proxy.plotFrame else { return }
                            let frame = geometry[anchor]
                            guard frame.contains(location) else { selectedDate = nil; return }
                            selectedDate = proxy.value(atX: location.x - frame.minX)
                        case .ended: selectedDate = nil
                        }
                    }
                    .accessibilityHidden(true)
            }
        }
        }
    }

    /// The day under the pointer: its date, each agent's figure beside its colour, and the day's total.
    private func dayTooltip(_ date: Date) -> some View {
        let day = selectedPoints.sorted { $0.agent.rawValue < $1.agent.rawValue }
        let total = metric == .tokens ? Format.tokens(day.reduce(0) { $0 + $1.tokens }) : Point.costText(of: day)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Text(date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 0)
                if day.count > 1 { Text(total).font(.caption.weight(.semibold).monospacedDigit()) }
            }
            if day.isEmpty {
                Text("No recorded usage").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(day) { point in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous).fill(point.agent.tint).frame(width: 8, height: 8)
                    Text(point.agent.shortName).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    Text(figure(point)).font(.caption.monospacedDigit().weight(.medium))
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(minWidth: 150)
        .background(HerdwayTheme.surface, in: RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous).strokeBorder(HerdwayTheme.border) }
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
    }
}

/// What a fix changed, and whether it can be taken back.
///
/// Shown whether or not the card is expanded, because the answer to "did that do anything?" is the point of
/// pressing the button. Numbers come from the same functions the sections read; a metric with no `after` yet
/// says so rather than printing a zero.
struct FixOutcomeStrip: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let outcome: FixOutcome
    var showTitle = false
    @State private var confirmingForce = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                IconTile(symbol: outcome.resolved ? "checkmark" : "arrow.triangle.2.circlepath",
                         tint: outcome.resolved ? Color.positive : Color.secondary, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(showTitle ? (outcome.findingTitle ?? outcome.fixLabel) : outcome.fixLabel)
                        .font(.caption.weight(.semibold)).lineLimit(2)
                    Text("\(Format.relative(outcome.appliedAt)) · \(outcome.check.label)"
                         + (outcome.resolved ? " · issue no longer reported" : ""))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                undoControl
            }
            ForEach(Array(outcome.lines.enumerated()), id: \.offset) { _, line in
                deltaLine(line)
            }
            if outcome.lines.isEmpty && outcome.startup == nil && outcome.prompts == nil {
                Text("This change has no comparable number to show.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let followUp = outcome.startup {
                StartupFollowUpLine(followUp: followUp)
            }
            if let prompts = outcome.prompts {
                PromptFollowUpLine(followUp: prompts)
            }
            if case .couldNotVerify(let reason) = outcome.check {
                Label(reason, systemImage: "info.circle")
                    .font(.caption2).foregroundStyle(.caution)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let reason = outcome.undo.reason, !outcome.undo.isAvailable {
                Label(reason, systemImage: "info.circle").font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
                .fill(outcome.resolved ? HerdwayTheme.positive.opacity(0.06) : HerdwayTheme.inset)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
                .strokeBorder(outcome.resolved ? HerdwayTheme.positive.opacity(0.28) : HerdwayTheme.border)
        }
        // Only a measured drop beyond the project's own spread earns it (plan §4, principle 5), once.
        .celebrates(model.confirmationMoments[outcome.recordID] ?? 0)
    }

    @ViewBuilder
    private func deltaLine(_ line: FixOutcome.Line) -> some View {
        let tint: Color = line.improved == true ? HerdwayTheme.accentText : line.improved == false ? .caution : .secondary
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(line.label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 6)
            Text(line.before.text).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.tertiary)
            Text(line.after?.text ?? "not checked")
                .font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(tint)
                // The one place motion is used: a number that changed, changing. Nowhere else.
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: line.after?.value)
            if let b = line.before.share, let a = line.after?.share {
                Text("(\(Format.percent(b)) → \(Format.percent(a)) of budget)")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(line.before.confidence == .measured ? "measured" : "estimated")
                .font(.system(size: 10, weight: .medium))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Color.secondary.opacity(0.12), in: Capsule())
                .foregroundStyle(.secondary)
                .help(line.before.confidence == .measured
                      ? "Read from your agents' own records."
                      : "Forecast from the files on disk. Herdway does not call it measured until a new session has measured it.")
        }
    }

    @ViewBuilder
    private var undoControl: some View {
        switch outcome.undo {
        case .available:
            Button("Undo") { undo(force: false) }.buttonStyle(.bordered).controlSize(.small)
        case .changedSinceFix, .unreadable:
            Button("Undo…") { confirmingForce = true }
                .buttonStyle(.bordered).controlSize(.small).tint(.caution)
                .confirmationDialog("Restore the backup anyway?", isPresented: $confirmingForce, titleVisibility: .visible) {
                    Button("Restore backup", role: .destructive) { undo(force: true) }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text((outcome.undo.reason ?? "") + " Restoring writes the backup back; what is there now is backed up first.")
                }
        case .undone(let at):
            Text("Undone \(Format.relative(at))").font(.caption2).foregroundStyle(.secondary)
        case .unchecked:
            // Restorable; the last scan simply did not reach this row to hash its files. `undo` re-checks.
            Button("Undo") { undo(force: false) }.buttonStyle(.bordered).controlSize(.small)
        case .unavailable:
            EmptyView()
        }
    }

    private func undo(force: Bool) {
        guard let record = model.fixRecords.first(where: { $0.id == outcome.recordID }) else { return }
        Task { await model.undo(record, force: force) }
    }
}

/// The change loop's last step (T75): the first session after a change to what loads at startup, measured, or
/// the sentence that says one has not started yet.
struct StartupFollowUpLine: View {
    let followUp: StartupFollowUp
    @State private var showing = false

    var body: some View {
        switch followUp {
        case .waiting:
            Label(followUp.waitingSentence ?? "", systemImage: "hourglass")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .confirmed(let c):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "checkmark.circle").font(.caption2).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.sentence).font(.caption).fixedSize(horizontal: false, vertical: true)
                    if let change = c.changeLabel {
                        Text(change).font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(c.isBeyondSpread ? HerdwayTheme.accentText : .secondary)
                    }
                }
                Spacer(minLength: 4)
                Text("measured")
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                    .foregroundStyle(.secondary)
                Button { showing.toggle() } label: {
                    Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("How this was measured")
                .popover(isPresented: $showing, arrowEdge: .bottom) {
                    Text(c.explanation).font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(18).frame(width: 340)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(c.sentence + (c.changeLabel.map { ", \($0)" } ?? "") + ", measured")
        }
    }
}

/// An allow rule's follow-up (T93): the prompts answered in the sessions after it, beside the median before, or the
/// sentence that says none has started yet. The words come from `PromptRuleCopy`; the ⓘ says what was counted and that
/// the count names no cause.
struct PromptFollowUpLine: View {
    let followUp: PromptFollowUp
    @State private var showing = false

    var body: some View {
        if followUp.stage == .waiting {
            Label(followUp.sentence, systemImage: "hourglass")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: followUp.stage == .done ? "checkmark.circle" : "circle.dotted").font(.caption2).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(followUp.sentence).font(.caption).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Text("measured")
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                    .foregroundStyle(.secondary)
                Button { showing.toggle() } label: {
                    Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("How this was measured")
                .popover(isPresented: $showing, arrowEdge: .bottom) {
                    Text(followUp.explanation).font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(18).frame(width: 340)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(followUp.sentence + ", measured")
        }
    }
}

// MARK: - The session timeline (T3)
//
// One chart, drawn twice: the Sessions pane draws a whole session with its axes, its legend and its hover;
// the Live Runtime card draws the same shape at the size of a card. Both read the split `RequestTimeline`
// produces from the transcript and the vendor's own counters; neither computes one.

extension RequestPart.Kind {
    /// One colour per band. Declared beside the drawing order so the chart, its legend and the hover cannot
    /// name a band one thing and colour it another.
    var color: Color {
        switch self {
        case .baseline: .secondary
        case .said: .blue
        case .wrote: .teal
        case .reasoning: .purple
        // Drawn at no height at all — the case exists to say a build did not count reasoning, not to size it —
        // so its colour is only ever seen in the legend.
        case .reasoningNotCounted: Color.purple.opacity(0.35)
        case .toolResult: .orange
        case .toolDefinitions: .brown
        case .image: .pink
        case .prompt: .green
        case .injected: .yellow
        case .unattributed: Color.gray.opacity(0.35)
        }
    }

    /// Bottom to top: what the session opened with, then what the model produced, then what came back to it,
    /// with the residual last. Fixed, so a band does not change places between two requests of one session.
    static let drawingOrder: [RequestPart.Kind] = [
        .baseline, .reasoning, .reasoningNotCounted, .said, .wrote,
        .toolResult, .toolDefinitions, .image, .prompt, .injected, .unattributed
    ]
}

extension TimelineGap {
    /// What the break is called on the chart.
    ///
    /// Only a `compact_boundary` record may say "compacted": 2 of this Mac's 13 Claude context drops carry
    /// one, 7 carry a `<command-name>` — `/model` and `/effort` rebuild the cached prefix — and 4 carry
    /// nothing, which is named and not explained.
    var label: String {
        switch cause {
        case .compaction(_, let pre, let post, _):
            // The boundary's own numbers where it wrote them, the counters either side where it did not:
            // Codex marks a compaction with a zeroed counter and no metadata at all.
            "compacted · \(Format.tokens(pre > 0 ? pre : from)) → \(Format.tokens(post > 0 ? post : to))"
        case .command(let name): "context reset · /\(name)"
        case .unexplained: "context reset"
        }
    }
}

/// One column of `RequestTimelineChart`: the split so far, and the counter beside it.
struct TimelineColumn: Identifiable, Hashable {
    /// The x value, and the id: the index of the last request the column stands for. The axis therefore reads
    /// request numbers whether or not the session was long enough to be bucketed.
    var id: Int { x }
    var x: Int
    /// A new series starts after a context reset; the counter must never connect the two prefixes.
    var run: Int
    var firstIndex: Int
    var lastIndex: Int
    /// The vendor's counter at `lastIndex` — the line, and what the stack is compared against.
    var context: Int
    /// Growth since the previous column. Nil on the first column and on any column holding a break, where the
    /// two counters describe different prefixes and their difference is not a growth.
    var growth: Int?
    /// Cumulative tokens by kind through `lastIndex`, in `RequestPart.Kind.drawingOrder`, zero kinds dropped.
    var bands: [TimelineBand]
    /// The request the bar's height and the readout's clock come from: the last one in the column.
    var point: RequestPoint
    /// Every request this column stands for, in order. `point` is the last of them.
    ///
    /// The readout's heading names a range (`#37–39`) and its change is the whole column's growth, so the
    /// contributor and the residual beside them have to be the whole column's too. Taken from `point` alone
    /// they were one request's — the file named under a heading covering three, and a residual that did not
    /// account for the growth printed next to it. 34 of this Mac's 321 Claude sessions are long enough to
    /// bucket; the longest draws 3 requests to a bar.
    var points: [RequestPoint]
    /// How many requests this column stands for. 1 unless the session is longer than the chart is wide.
    var span: Int
    /// The offset in `points` where the stack this bar draws last started again: a baseline (the session's
    /// first request, or the first after a break), or every point of a Codex thread, whose one part per turn
    /// is the whole context. 0 when the stack carried through the whole bucket.
    ///
    /// The readout names contributors from here on only. Summed over the whole bucket it named what the bar
    /// does not draw — "turn 70.0K" beside a Codex bar 40.0K high, the sum of two turns' whole contexts.
    var stackStart: Int = 0
}

struct TimelineBand: Identifiable, Hashable {
    var id: String { kind.rawValue }
    var kind: RequestPart.Kind
    var tokens: Int
}

/// The chart's data, apart from the chart.
///
/// A free function on an enum, never a `static func` on the `View`: such a function inherits `@MainActor`
/// and a test calling it off the main queue traps in `dispatch_assert_queue`.
enum TimelineColumns {
    /// The widest a session is drawn at one bar per request.
    ///
    /// Two reasons. Width: at a 1440 pt window the chart has what is left after the sidebar and the 340 pt
    /// table beside it, roughly 900 pt, so 300 bars is 3 pt each and anything narrower is a hairline. Cost:
    /// the whole stack redraws on every hover frame, and 300 columns of the ten kinds is 3,000 marks. Of the
    /// 321 Claude sessions on this Mac, 287 (89 %) are under 300 requests and draw one bar each; the longest
    /// is 793 and draws 3 requests to a bar.
    static let maxColumns = 300

    static func build(_ timeline: SessionTimeline, limit: Int = maxColumns) -> [TimelineColumn] {
        let points = timeline.points
        guard !points.isEmpty else { return [] }
        let span = max(1, Int((Double(points.count) / Double(max(1, limit))).rounded(.up)))
        var columns: [TimelineColumn] = []
        var running: [RequestPart.Kind: Int] = [:]
        var bucket: [RequestPoint] = []
        var stackStart = 0
        var previousContext: Int? = nil
        var previousRun: Int? = nil
        var run = 0

        func flush() {
            guard let first = bucket.first, let last = bucket.last else { return }
            let bands = RequestPart.Kind.drawingOrder.compactMap { kind -> TimelineBand? in
                guard let tokens = running[kind], tokens > 0 else { return nil }
                return TimelineBand(kind: kind, tokens: tokens)
            }
            columns.append(TimelineColumn(x: last.index, run: run, firstIndex: first.index, lastIndex: last.index,
                                          context: last.context,
                                          growth: previousRun == run ? previousContext.map { last.context - $0 } : nil,
                                          bands: bands, point: last, points: bucket, span: bucket.count,
                                          stackStart: stackStart))
            previousContext = last.context
            previousRun = run
            bucket = []
            stackStart = 0
        }

        // Claude's parts are what arrived since the previous request, so a bar carries every part before it
        // and its top is the context the split accounts for. Codex's one part per turn is the whole context
        // of that turn — a cumulative counter already — and adding those together would draw the sum of every
        // turn instead of the context, so its bars stand alone.
        let cumulative = timeline.hasParts
        for p in points {
            // A baseline point is the whole context, not an addition to it — the session's first request, or
            // the first after a break rebuilt the prefix. What stood before it is no longer being sent, so the
            // stack starts again rather than carrying a total the model is no longer charged for.
            if p.isBaseline {
                // A bucket spanning a reset would discard its earlier requests and put the break at its last
                // request. Close it first, even if this adds a column at the reset.
                if !bucket.isEmpty { flush() }
                if !columns.isEmpty { run += 1 }
                running = [:]
                stackStart = 0
            } else if !cumulative {
                running = [:]
                stackStart = bucket.count
            }
            for part in p.parts where part.tokens > 0 { running[part.kind, default: 0] += part.tokens }
            bucket.append(p)
            if bucket.count >= span { flush() }
        }
        flush()
        return columns
    }

    /// The kinds the legend prints, in drawing order.
    ///
    /// Taken from the parts rather than from the bands, so `reasoningNotCounted` — zero tokens, and therefore
    /// no band — still appears. That case is the sentence "this build did not count reasoning", and the
    /// legend is where it is said; 0 of this Mac's 14,462 requests on 2.1.224 and 2.1.227 carry the counter.
    static func legendKinds(_ timeline: SessionTimeline) -> [RequestPart.Kind] {
        var present: Set<RequestPart.Kind> = []
        for point in timeline.points { for part in point.parts { present.insert(part.kind) } }
        return RequestPart.Kind.drawingOrder.filter { present.contains($0) }
    }

    /// The column a request index falls in, for placing a gap's rule.
    static func column(containing index: Int, in columns: [TimelineColumn]) -> TimelineColumn? {
        columns.first { $0.firstIndex <= index && index <= $0.lastIndex }
    }

    /// The column nearest an x value the chart handed back. A numeric x scale interpolates between bars, and
    /// a bucketed session has no column at most integers.
    static func nearest(to x: Int, in columns: [TimelineColumn]) -> TimelineColumn? {
        columns.min { abs($0.x - x) < abs($1.x - x) }
    }

    /// The bar a click pins, or nil when the click lets go: the column under the pointer, found by the same
    /// `nearest` the readout and the highlight use, so what is kept is that column's own x.
    ///
    /// The click kept the chart's raw x. On a bucketed session most integers have no column — a 793-request
    /// session draws a bar at every third request — so a second click on the pinned bar, a pixel to one side,
    /// compared 5 with 6 and pinned the same bar again instead of letting it go.
    static func toggledPin(_ pinned: Int?, at hovered: Int?, in columns: [TimelineColumn]) -> Int? {
        let x = hovered.flatMap { nearest(to: $0, in: columns)?.x }
        return pinned != nil && pinned == x ? nil : x
    }
}

/// What the row above the chart says about one column.
struct TimelineReadout: Hashable {
    /// "#38 · 14:22 · 512K sent".
    var heading: String
    /// "+23.4K since #37". Empty on the first bar and on one that follows a break.
    var change: String
    /// "Read 14-optimization-plan.md 17.1K" — the largest contributor, which is what a bar is usually about.
    var largest: String?
    /// The file that contributor named, when it named one. The click target.
    var largestPath: String?
    /// "2.1K unattributed", or "parts run 3.1K above the counter". Nil when the two agree exactly.
    var residual: String?
    /// Names from the same request gap as an unexplained increase; no token cost is assigned to them.
    var residualHelp: String? = nil

    /// Opposite errors on separate requests can cancel in the agreement ratio.
    static func residuals(in points: [RequestPoint]) -> (unattributed: Int, excess: Int) {
        points.reduce(into: (unattributed: 0, excess: 0)) { counts, point in
            counts.unattributed += max(0, point.unattributed)
            counts.excess -= min(0, point.unattributed)
        }
    }

    static func build(_ column: TimelineColumn, previous: TimelineColumn?) -> TimelineReadout {
        let point = column.point
        let name = column.span == 1 ? "#\(column.x)" : "#\(column.firstIndex)–\(column.lastIndex)"
        var heading = name
        if let at = point.at { heading += " · \(Format.clock(at))" }
        heading += " · \(Format.tokens(column.context)) sent"

        var change = ""
        if let growth = column.growth, let previous {
            let sign = growth < 0 ? "−" : "+"
            let from = previous.span == 1 ? "#\(previous.x)" : "#\(previous.lastIndex)"
            change = "\(sign)\(Format.tokens(abs(growth))) since \(from)"
        }

        // Over every request the column stands for, not only the last of them. The same contributor can
        // arrive in two requests of one bucket — a file read twice — so they are summed by what they name
        // rather than ranked one request at a time. Ties by label, because a dictionary's order is not one.
        //
        // The residual is not a contributor and is never offered as one: it is the part of the growth Herdway
        // could not name.
        //
        // From where the bar's stack last started again, though, not from the start of the bucket: a part
        // before a baseline is not in the bar, and a Codex turn's one part is the whole context.
        var contributors: [String: RequestPart] = [:]
        let stacked = column.points[min(column.stackStart, column.points.count)...]
        for part in stacked.flatMap(\.parts) where part.kind != .unattributed && part.tokens > 0 {
            let key = "\(part.kind.rawValue)|\(part.label)|\(part.path ?? "")"
            if var existing = contributors[key] { existing.tokens += part.tokens; contributors[key] = existing }
            else { contributors[key] = part }
        }
        let top = contributors.values.max { ($0.tokens, $1.label) < ($1.tokens, $0.label) }
        var largest: String? = nil
        if let top {
            var text = top.label.isEmpty ? top.kind.label : top.label
            if let path = top.path { text += " " + URL(fileURLWithPath: path).lastPathComponent }
            largest = text + " " + Format.tokens(top.tokens)
        }

        let (unattributed, excess) = residuals(in: column.points)
        var residual: String? = nil
        if unattributed > 0 { residual = "\(Format.tokens(unattributed)) unattributed" }
        if excess > 0 {
            let over = "parts run \(Format.tokens(excess)) above the counter"
            residual = [residual, over].compactMap { $0 }.joined(separator: " · ")
        }

        let surfaced = Array(Set(column.points.filter { $0.unattributed > 0 }.flatMap(\.surfacedToolNames))).sorted()
        var residualHelp: String? = nil
        if unattributed > 0, !surfaced.isEmpty {
            residual = (residual ?? "") + " · \(Format.count(surfaced.count, "tool name")) recorded"
            let shown = surfaced.prefix(8).joined(separator: ", ")
            let more = surfaced.count > 8 ? " and \(surfaced.count - 8) more" : ""
            residualHelp = "Deferred tool names recorded between these requests: \(shown)\(more). This transcript does not say whether their definitions entered context or how much of the gap they explain."
        }
        // Known to have entered context — a ToolSearch result expands into the definition, and Claude Code
        // records the deltas whose definitions it sent — but not sized: too few clean loads of these tools in
        // the user's transcripts to measure what one costs.
        let unsized = Array(Set(column.points.filter { $0.unattributed > 0 }.flatMap(\.unsizedDefinitionNames))).sorted()
        if unattributed > 0, !unsized.isEmpty {
            residual = (residual ?? "") + " · \(Format.count(unsized.count, "definition")) not sized"
            let shown = unsized.prefix(8).joined(separator: ", ") + (unsized.count > 8 ? " and \(unsized.count - 8) more" : "")
            let sentence = "The definitions of \(shown) entered context here. Herdway sizes a definition only after measuring at least \(ToolTokenCalibration.minimumDefinitionLoads) loads of it in your transcripts, so their share of the unexplained growth is unknown."
            residualHelp = [residualHelp, sentence].compactMap { $0 }.joined(separator: " ")
        }

        return TimelineReadout(heading: heading, change: change, largest: largest,
                               largestPath: top?.path, residual: residual, residualHelp: residualHelp)
    }
}

/// One session's context, request by request, and what put it there.
struct RequestTimelineChart: View {
    let timeline: SessionTimeline
    /// Called when the reader clicks a contributor that names a file.
    var onSelectPath: ((String) -> Void)? = nil
    var height: CGFloat = 220
    @State private var hovered: Int?
    /// A clicked bar keeps the readout when the pointer leaves, so a number can be read and copied. The column's
    /// own x, from `TimelineColumns.toggledPin`, never the pixel's.
    @State private var pinned: Int?

    private var columns: [TimelineColumn] { TimelineColumns.build(timeline) }
    private var kinds: [RequestPart.Kind] { TimelineColumns.legendKinds(timeline) }

    private func explored(in columns: [TimelineColumn]) -> TimelineColumn? {
        guard let x = hovered ?? pinned else { return nil }
        return TimelineColumns.nearest(to: x, in: columns)
    }

    var body: some View {
        let columns = self.columns
        let selected = explored(in: columns)
        let kinds = self.kinds
        let runCounts = Dictionary(grouping: columns, by: \.run).mapValues { $0.count }
        // Drawn only when the session came near the window; below that the rule is a line at the top of an
        // empty chart, which says nothing the axis does not. In `Double`: the window is read out of the agent's
        // file, and `w * 6` trapped on any value above `Int.max / 6` (≈1.5e18), which `JSONC.int` accepts.
        let window = timeline.contextWindow.flatMap { w -> Int? in
            Double(columns.map(\.context).max() ?? 0) > Double(w) * 0.6 ? w : nil
        }
        VStack(alignment: .leading, spacing: 10) {
            readoutRow(selected, columns: columns).frame(height: 20)
            Chart {
                ForEach(columns) { column in
                    ForEach(column.bands) { band in
                        BarMark(x: .value("Request", column.x), y: .value("Tokens", band.tokens))
                            .foregroundStyle(by: .value("Part", band.kind.label))
                    }
                }
                // The vendor's own counter over the stack: where the two part company, by how much, and in
                // which direction, is the one thing a stacked chart of an estimate has to show.
                ForEach(columns) { column in
                    LineMark(x: .value("Request", column.x), y: .value("Context", column.context),
                             series: .value("Run", column.run))
                        .foregroundStyle(.primary)
                        .lineStyle(StrokeStyle(lineWidth: 1))
                    if runCounts[column.run] == 1 {
                        PointMark(x: .value("Request", column.x), y: .value("Context", column.context))
                            .foregroundStyle(.primary)
                            .symbol(.circle).symbolSize(12)
                    }
                }
                ForEach(gapRules(columns), id: \.x) { rule in
                    RuleMark(x: .value("Break", rule.x))
                        .foregroundStyle(Color.secondary.opacity(0.35))
                        .lineStyle(StrokeStyle(lineWidth: 3))
                        .annotation(position: .top, alignment: .center, spacing: 2) {
                            if rule.annotated {
                                Text(rule.label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                }
                if let selected {
                    RuleMark(x: .value("Selected request", selected.x))
                        .foregroundStyle(Color.accentColor.opacity(0.5))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                }
                if let window {
                    RuleMark(y: .value("Window", window))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .foregroundStyle(.secondary)
                        .annotation(position: .top, alignment: .trailing, spacing: 2) {
                            Text("\(Format.tokens(window)) window").font(.caption2).foregroundStyle(.secondary)
                        }
                }
            }
            .chartForegroundStyleScale(domain: kinds.map(\.label), range: kinds.map(\.color))
            .chartYAxis { AxisMarks { v in AxisGridLine(); AxisValueLabel { if let d = v.as(Double.self) { Text(Format.tokens(d.clampedInt)) } } } }
            .chartXAxis { AxisMarks { v in
                AxisGridLine()
                // Both accessors: the scale is Int-backed, and a linear axis may hand its marks back as
                // Doubles. An axis with no labels is a silent failure, so neither reading is assumed.
                AxisValueLabel {
                    if let i = v.as(Int.self) { Text("#\(i)") }
                    else if let d = v.as(Double.self) { Text("#\(d.clampedInt)") }
                }
            } }
            .chartLegend(position: .bottom, spacing: 8)
            .chartXSelection(value: $hovered)
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                guard let anchor = proxy.plotFrame else { return }
                                let frame = geometry[anchor]
                                guard frame.contains(location) else { hovered = nil; return }
                                hovered = proxy.value(atX: location.x - frame.minX)
                            case .ended: hovered = nil
                            }
                        }
                        .onTapGesture { pinned = TimelineColumns.toggledPin(pinned, at: hovered, in: columns) }
                        .accessibilityHidden(true)
                }
            }
            .frame(height: height)
        }
    }

    @ViewBuilder
    private func readoutRow(_ column: TimelineColumn?, columns: [TimelineColumn]) -> some View {
        HStack(spacing: 10) {
            if let column {
                let index = columns.firstIndex { $0.x == column.x } ?? 0
                let readout = TimelineReadout.build(column, previous: index > 0 ? columns[index - 1] : nil)
                Text(readout.heading).font(.caption.monospacedDigit().weight(.semibold))
                if !readout.change.isEmpty {
                    Text(readout.change).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if let largest = readout.largest {
                    if let path = readout.largestPath, let onSelectPath {
                        Button { onSelectPath(path) } label: {
                            Text(largest).font(.caption.monospacedDigit())
                        }
                        .buttonStyle(.inlineLink).help(FS.abbreviate(path))
                    } else {
                        Text(largest).font(.caption.monospacedDigit())
                    }
                }
                if let residual = readout.residual {
                    Text(residual).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .help(readout.residualHelp ?? ScreenNote.timelineAttribution.text)
                }
            } else {
                Label(timeline.hasParts ? "Explore a request to compare its counter and estimated parts" : "Explore a turn to see its recorded context",
                      systemImage: "cursorarrow.rays")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
    }

    private struct GapRule: Hashable { let x: Int; let label: String; let annotated: Bool }

    /// A break is drawn at the first bar after it, which is the bar whose stack starts again.
    ///
    /// Annotated only while there are few enough for the labels not to overlap: a Claude session has at most
    /// a couple of drops (13 in 49,439 pairs here), while a Codex thread compacts repeatedly — 519 markers in
    /// the 400 newest rollouts. Past that the rules are still drawn and the hover still names them.
    private func gapRules(_ columns: [TimelineColumn]) -> [GapRule] {
        let annotated = timeline.gaps.count <= 4
        var seen: Set<Int> = []
        return timeline.gaps.compactMap { gap in
            guard let column = TimelineColumns.column(containing: gap.beforeIndex, in: columns) else { return nil }
            guard seen.insert(column.firstIndex).inserted else { return nil }
            return GapRule(x: column.firstIndex, label: gap.label, annotated: annotated)
        }
    }
}

/// A live session's context over its last requests: the same shape at the size of a card.
///
/// No axes, no legend, no hover — the number above it already says where it is now, and this says how it got
/// there. Draws nothing at all with fewer than two points.
struct ContextSparkline: View {
    /// Oldest first. Each value is the context one request was sent with.
    let points: [Int]
    /// The window, for the dashed rule. Nil draws none.
    var window: Int? = nil
    var tint: Color = .accentColor
    /// Indices in `points` where the vendor's counter restarted, drawn as a break rather than a fall.
    var breaks: Set<Int> = []
    var height: CGFloat = 44

    /// Which unbroken run each point belongs to: a new run starts at every break, so the line stops at a
    /// compaction instead of drawing it as a fall. `nonisolated`, for the reason `contextBreaks` gives.
    nonisolated static func runs(count: Int, breaks: Set<Int>) -> [Int] {
        var run = 0
        return (0..<count).map { index in
            if breaks.contains(index) { run += 1 }
            return run
        }
    }

    /// A one-reading run has no line segment. Draw that reading as a point so a session with frequent
    /// compactions does not show an empty sparkline despite having real counters on both sides.
    nonisolated static func isolatedIndices(count: Int, breaks: Set<Int>) -> Set<Int> {
        guard count > 0 else { return [] }
        var isolated: Set<Int> = []
        var start = 0
        for index in 1...count where index == count || breaks.contains(index) {
            if index - start == 1 { isolated.insert(start) }
            start = index
        }
        return isolated
    }

    var body: some View {
        // One point is a number, not a shape, and the card is already showing the number.
        if points.count >= 2 {
            let runs = Self.runs(count: points.count, breaks: breaks)
            let isolated = Self.isolatedIndices(count: points.count, breaks: breaks)
            // An area under a line rather than a bar per request. Bars were right for a long series and wrong
            // for a short one: a session two requests old drew two thick bars pinned to the card's edges with
            // nothing between them. The line reads the same at two points and at two hundred.
            Chart {
                ForEach(Array(points.enumerated()), id: \.offset) { index, value in
                    AreaMark(x: .value("Request", index), y: .value("Context", value),
                             series: .value("Run", runs[index]), stacking: .unstacked)
                        .foregroundStyle(LinearGradient(colors: [tint.opacity(0.22), tint.opacity(0.02)],
                                                        startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("Request", index), y: .value("Context", value),
                             series: .value("Run", runs[index]))
                        .foregroundStyle(tint)
                        .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.monotone)
                    if isolated.contains(index) {
                        PointMark(x: .value("Request", index), y: .value("Context", value))
                            .foregroundStyle(tint)
                            .symbol(.circle).symbolSize(12)
                    }
                }
                ForEach(Array(breaks).sorted(), id: \.self) { index in
                    RuleMark(x: .value("Break", index))
                        .foregroundStyle(Color.secondary.opacity(0.45))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 2]))
                }
                // In `Double`, for the reason `RequestTimelineChart.body` gives: `window * 6` can trap.
                if let window, Double(points.max() ?? 0) > Double(window) * 0.6 {
                    RuleMark(y: .value("Window", window))
                        .foregroundStyle(.secondary)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
            }
            // Against the window where there is one, so the line stands as high as the bar above it says the
            // context is: a session at 52 % draws at half height. Scaled to its own points instead, four requests
            // that barely moved drew a flat line pinned to the top of the card.
            .chartYScale(domain: 0...Double(max(window ?? 0, points.max() ?? 0, 1)))
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartLegend(.hidden)
            .frame(height: height)
            .accessibilityHidden(true)
        }
    }
}
