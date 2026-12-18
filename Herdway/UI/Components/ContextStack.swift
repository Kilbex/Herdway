import SwiftUI

// MARK: - T78 · The context stack you can act on
//
// EXPERIENCE_PLAN §5.6: the preflight bar is the hero of a project's page. What loads before the first prompt is
// one stack — the forecast's components by category, hatched because Herdway estimated them (§4.1) — with the
// first-turn median this project's own sessions measured as a solid marker on the same scale. What that median
// holds beyond the components stays unattributed and is drawn as such (U7, T65 Exit B). A median below the
// components draws no negative band; the marker stands inside the stack instead, as the session timeline's
// counter line does over parts that run above it.
//
// Hovering a segment brings its rows forward; clicking it, or Return or Space on it, filters the rows to it. Each
// row opens its Inventory record, where the switch for it already is, so this page adds no second toggle. There is
// no what-if: Claude Code's listing budget is not linear — taking one skill away can bring another's description
// back — so a segment taken away is never drawn (§10).
//
// RECORD_PLAN T94 adds one line under the legend for Claude Code: the MCP part in tools, sent in full and announced by
// name, marked measured when a session's record decided it (`ContextStackMCPLine`, `MCPToolSplit`).

/// The stack as data: which segments, in what order, how wide, and what each one says. Pure and value-typed, so
/// every rule the bar is drawn by can be asserted without a window.
struct ContextStack: Hashable, Sendable {
    /// What a segment stands for, and its identity: one per category, and one remainder.
    enum Part: Hashable, Sendable {
        case category(ContextCategory)
        /// The measured median less everything identified, when the median is the larger.
        case unattributed

        var category: ContextCategory? {
            if case .category(let c) = self { return c }
            return nil
        }
    }

    struct Segment: Identifiable, Hashable, Sendable {
        var part: Part
        var id: Part { part }
        /// The tokens of its startup rows whose size is known; for `.unattributed`, the remainder itself.
        var tokens: Int
        /// Startup rows whose size nothing measured: an unbenched MCP server, a hook's run-time output, a file Herdway
        /// could not read. Listed, and never counted as zero.
        var unsized: Int
        /// False only when every sized row in it was measured. The forecaster estimates every row today, so today
        /// every component is hatched; a measured one would be drawn solid and read as measured.
        var isEstimated: Bool
        /// Whether it has a width in the bar. A category whose startup rows are all unsized has none, and the
        /// legend says so in words instead.
        var isDrawn: Bool { tokens > 0 }
    }

    struct Measured: Hashable, Sendable {
        /// The median first-turn context of this project's sessions (`ContextForecast.measuredMedian`).
        var median: Int
        /// How many sessions it is the median of: the newest twelve at most, as the forecaster keeps them.
        var sessions: Int
    }

    /// One drawn segment's place in the bar, in points from its leading edge.
    struct Placement: Hashable, Sendable {
        var part: Part
        var x: Double
        var width: Double
    }

    /// Every category with a startup row that has a size or is waiting for one, in `ContextCategory` order — the
    /// order its colours were chosen to keep neighbours apart in — then the unattributed remainder, last.
    let segments: [Segment]
    let measured: Measured?
    /// Every sized startup row together: what Herdway can name. `ContextForecast.estimatedTotal`.
    let identified: Int
    /// The part of `identified` that is not the agent's own system prompt and tools: "your setup", the split the
    /// Overview quotes (`ContextForecast.namedControllable`).
    let setup: Int
    /// What loads only on demand, and is kept out of the bar: path-scoped rules, schemas behind tool search.
    let onDemand: Int
    let onDemandUnsized: Int
    /// The bar's whole length in tokens: the larger of the identified stack and the measured median.
    let scale: Int
    let contextWindow: Int
    /// RECORD_PLAN T94: the MCP part in tools — sent in full, announced by name — and where that split came from. Nil
    /// for every agent but Claude Code, and for a project with no MCP server.
    let mcpSplit: MCPToolSplit?

    init(_ forecast: ContextForecast) {
        let startup = forecast.items.filter { !$0.deferred }
        var segments: [Segment] = []
        for category in ContextCategory.allCases {
            let rows = startup.filter { $0.category == category }
            let sized = rows.filter { !$0.tokensUnknown }
            let tokens = sized.reduce(0) { $0 + $1.tokens }
            let unsized = rows.count - sized.count
            // A category of known zeros alone — an empty CLAUDE.md, a skill Codex's budget left out — has nothing
            // to draw and nothing unknown. Its rows are still in the list.
            guard tokens > 0 || unsized > 0 else { continue }
            segments.append(Segment(part: .category(category), tokens: tokens, unsized: unsized,
                                    isEstimated: tokens == 0 || sized.contains { $0.isEstimated && $0.tokens > 0 }))
        }
        let identified = segments.reduce(0) { $0 + $1.tokens }
        let measured = forecast.measuredMedian.map { Measured(median: $0, sessions: forecast.measuredFirstTurn.count) }
        // `ContextForecast.unattributedStartup`, kept only where it is positive: the Doctor reads the same number.
        if let measured, measured.median > identified {
            segments.append(Segment(part: .unattributed, tokens: measured.median - identified, unsized: 0, isEstimated: true))
        }
        let deferred = forecast.items.filter(\.deferred)
        self.segments = segments
        self.measured = measured
        self.identified = identified
        self.setup = segments.filter { $0.part != .category(.systemPrompt) && $0.part != .unattributed }.reduce(0) { $0 + $1.tokens }
        self.onDemand = deferred.filter { !$0.tokensUnknown }.reduce(0) { $0 + $1.tokens }
        self.onDemandUnsized = deferred.filter(\.tokensUnknown).count
        self.scale = max(1, identified, measured?.median ?? 0)
        self.contextWindow = forecast.contextWindow
        self.mcpSplit = forecast.mcpSplit
    }

    /// "MCP tools · 3 sent, 41 deferred" — the line under the legend, when there is a split to state.
    var mcpLine: String? { mcpSplit.map(DeferredToolsCopy.line) }

    /// The segments the bar draws, which are the ones arrow keys move between.
    var drawn: [Segment] { segments.filter(\.isDrawn) }

    func segment(_ part: Part) -> Segment? { segments.first { $0.part == part } }

    /// How far the identified stack runs past the measured median, when it does. Never drawn as a band.
    var overcount: Int? {
        guard let measured, identified > measured.median else { return nil }
        return identified - measured.median
    }

    // MARK: Geometry

    /// Where each drawn segment goes in a bar `width` points long, `gap` apart.
    ///
    /// The drawn segments' tokens add up to `scale` — the median's remainder is drawn when the median is the larger,
    /// and nothing is when it is not — so they fill the bar exactly. Widths are shares of it, except that none is
    /// narrower than `minimum`, because a 40-token rule file is still something to point at; what that costs is
    /// taken from the wider segments in proportion to their width above the minimum, so the bar keeps its length.
    func layout(width: Double, gap: Double = 1.5, minimum: Double = 4) -> [Placement] {
        let drawn = self.drawn
        guard !drawn.isEmpty, width > 0 else { return [] }
        let usable = max(0, width - gap * Double(drawn.count - 1))
        var widths = drawn.map { usable * Double($0.tokens) / Double(scale) }
        let floor = minimum * Double(drawn.count) <= usable ? minimum : 0
        let short = widths.indices.filter { widths[$0] < floor }
        if !short.isEmpty {
            let needed = short.reduce(0) { $0 + (floor - widths[$1]) }
            let roomy = widths.indices.filter { widths[$0] >= floor }
            let spare = roomy.reduce(0) { $0 + (widths[$1] - floor) }
            if spare > 0 {
                let share = min(1, needed / spare)
                for i in roomy { widths[i] -= (widths[i] - floor) * share }
                for i in short { widths[i] = floor }
            }
        }
        var x = 0.0
        return drawn.indices.map { i in
            defer { x += widths[i] + gap }
            return Placement(part: drawn[i].part, x: x, width: widths[i])
        }
    }

    /// Where the measured median falls in `placements`: inside the segment that holds that many tokens, so the
    /// marker lands on the right side of a sliver the layout widened. Nil with no measurement.
    func markerX(in placements: [Placement]) -> Double? {
        guard let median = measured?.median, let last = placements.last else { return nil }
        var before = 0
        for placement in placements {
            guard let tokens = segment(placement.part)?.tokens, tokens > 0 else { continue }
            if median <= before + tokens {
                return placement.x + placement.width * Double(median - before) / Double(tokens)
            }
            before += tokens
        }
        return last.x + last.width
    }

    /// The drawn segment under a point `x` along the bar. A point in the gap between two belongs to the nearer.
    static func part(at x: Double, in placements: [Placement]) -> Part? {
        guard let first = placements.first, let last = placements.last,
              x >= first.x, x <= last.x + last.width else { return nil }
        return placements.min { distance(x, $0) < distance(x, $1) }?.part
    }

    private static func distance(_ x: Double, _ p: Placement) -> Double {
        x < p.x ? p.x - x : x > p.x + p.width ? x - (p.x + p.width) : 0
    }

    // MARK: Keyboard and filter

    /// The segment an arrow key lands on.
    ///
    /// With none chosen yet — or one this stack does not draw, after a switch of agent — the first press lands on
    /// the filtered segment if it is drawn, else on the first segment for Right and the last for Left. After that
    /// each press steps one segment along and stops at either end. Gaining focus chooses nothing by itself, so a
    /// bar that merely receives focus does not single a segment out and step the rest of the page back.
    static func moved(from current: Part?, by step: Int, in parts: [Part], filter: ContextCategory? = nil) -> Part? {
        guard !parts.isEmpty else { return nil }
        guard let current, let index = parts.firstIndex(of: current) else {
            if let filter, parts.contains(.category(filter)) { return .category(filter) }
            return step < 0 ? parts.last : parts.first
        }
        return parts[min(parts.count - 1, max(0, index + step))]
    }

    /// The rows' filter after a segment is activated: its category, or none when it was the filter already. The
    /// unattributed remainder has no rows, so activating it leaves the filter as it was.
    static func toggled(_ filter: ContextCategory?, by part: Part) -> ContextCategory? {
        guard let category = part.category else { return filter }
        return filter == category ? nil : category
    }

    /// The part the bar is about right now: the one under the pointer, else the one keyboard focus is on, else the
    /// filtered one. Nil when nothing is singled out, and then nothing steps back.
    static func lead(hovered: Part?, focused: Part?, filter: ContextCategory?) -> Part? {
        hovered ?? focused ?? filter.map(Part.category)
    }

    /// The rows under the bar, in reading order: what loads at startup, largest first; then what loads at startup
    /// with no known size; then what loads on demand. Label and path break ties, so the order is the same on
    /// every render rather than whatever an unstable sort makes of equal sizes.
    static func rows(_ items: [ContextItem], filter: ContextCategory?) -> [ContextItem] {
        func rank(_ item: ContextItem) -> Int { item.deferred ? 2 : item.tokensUnknown ? 1 : 0 }
        return items.filter { filter == nil || $0.category == filter }.sorted { a, b in
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            if a.tokens != b.tokens { return a.tokens > b.tokens }
            if a.label != b.label { return a.label.localizedStandardCompare(b.label) == .orderedAscending }
            return (a.path ?? "") < (b.path ?? "")
        }
    }

    /// Whether a row steps back while `lead` is singled out: only when it is another category's and the rows on
    /// screen include some of the lead's. Pointing at the unattributed remainder, which no row explains, or at a
    /// category the filter has hidden, dims nothing.
    static func rowIsDimmed(_ row: ContextCategory, lead: Part?, visible: [ContextItem]) -> Bool {
        guard let category = lead?.category, row != category else { return false }
        return visible.contains { $0.category == category }
    }

    // MARK: Words

    /// The sentence the card leads with (§4.2): measured where there is a measurement, "≈" where Herdway
    /// estimated, and the setup's share only where it is a share of something larger.
    var headline: String {
        let share = "≈\(Format.tokens(setup)) of that is your setup"
        if let measured {
            let lead = "Sessions start with \(Format.tokens(measured.median)) tokens"
            return setup > 0 && setup < measured.median ? lead + "; " + share : lead
        }
        guard identified > 0 else { return "Nothing loaded before the first prompt has a size yet" }
        let lead = "A session starts with ≈\(Format.tokens(identified)) tokens"
        return setup > 0 && setup < identified ? lead + "; " + share : lead
    }

    /// What VoiceOver reads for a segment: "<category>: ≈<tokens> tokens, estimated", or "measured".
    func accessibilityLabel(_ segment: Segment) -> String {
        switch segment.part {
        case .unattributed:
            return "Unattributed: ≈\(Format.tokens(segment.tokens)) tokens, measured but not attributed"
        case .category(let category):
            guard segment.tokens > 0 else { return "\(category.label): size not known" }
            var text = segment.isEstimated
                ? "\(category.label): ≈\(Format.tokens(segment.tokens)) tokens, estimated"
                : "\(category.label): \(Format.tokens(segment.tokens)) tokens, measured"
            if segment.unsized > 0 { text += "; \(segment.unsized) more of unknown size" }
            return text
        }
    }

    /// What VoiceOver reads for the marker.
    static func markerLabel(_ measured: Measured) -> String {
        "measured first-turn median \(Format.tokens(measured.median)) over \(Format.count(measured.sessions, "session"))"
    }

    /// The marker's caption on screen.
    static func markerCaption(_ measured: Measured) -> String {
        "measured \(Format.tokens(measured.median)) · \(Format.count(measured.sessions, "session"))"
    }

    /// What stands where the marker would, when no session of this agent in this project recorded a first turn:
    /// no marker and no figure — a zero there would read as a measurement — just the fact.
    static let unmeasuredCaption = "not measured"
    static let unmeasuredLabel = "No measured first-turn median"

    /// A segment's figure in the legend. "—" for a category with no known size, never "0"; a "+" where some of its
    /// rows have none, as a day's cost reads "$12+" when some of its records were not priced.
    func figure(_ segment: Segment) -> String {
        switch segment.part {
        case .unattributed:
            return "≈" + Format.tokens(segment.tokens)
        case .category:
            guard segment.tokens > 0 else { return "—" }
            return (segment.isEstimated ? "≈" : "") + Format.tokens(segment.tokens) + (segment.unsized > 0 ? "+" : "")
        }
    }

    /// The legend's last entry: what stays out of the bar because it loads on demand. Nil when nothing does.
    var onDemandCaption: String? {
        if onDemand > 0 { return "≈\(Format.tokens(onDemand))\(onDemandUnsized > 0 ? "+" : "") on demand" }
        return onDemandUnsized > 0 ? "more on demand, size not known" : nil
    }

    /// The estimate against the median, as the preflight card used to print it under the measured figure.
    /// Rounded before the sign is chosen: a 0.25 % shortfall printed "-0%".
    static func deltaText(estimate: Int, measured: Int) -> String {
        let percent = (Double(estimate - measured) / Double(max(1, measured)) * 100).rounded()
        return String(format: "estimate %@%.0f%% vs measured", percent >= 0 ? "+" : "", percent == 0 ? 0 : percent)
    }
}

// MARK: - The card

/// The hero of a project's page: one sentence, the stack, its legend and the rows behind it.
struct ContextStackCard: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let forecast: ContextForecast
    let agents: [AgentKind]
    @Binding var agent: AgentKind

    @State private var hovered: ContextStack.Part?
    @State private var filter: ContextCategory?
    @State private var focusedPart: ContextStack.Part?
    @FocusState private var barFocused: Bool
    /// Whether every row is listed, or the first `collapsedRows`.
    @State private var showsAllRows = false

    /// The rows listed before "Show all": past them the table used to scroll inside the page's own scroll, which caught
    /// the wheel halfway down the page.
    static let collapsedRows = 14

    /// `filter` and `hovered` start empty on the page; a review render passes them to draw those states.
    init(forecast: ContextForecast, agents: [AgentKind], agent: Binding<AgentKind>,
         filter: ContextCategory? = nil, hovered: ContextStack.Part? = nil) {
        self.forecast = forecast
        self.agents = agents
        self._agent = agent
        self._filter = State(initialValue: filter)
        self._hovered = State(initialValue: hovered)
    }

    var body: some View {
        let stack = ContextStack(forecast)
        let rows = ContextStack.rows(forecast.items, filter: filter)
        let keyboard = barFocused ? focusedPart : nil
        VStack(alignment: .leading, spacing: 12) {
            header(stack)
            // Focusable, with the system's own ring saying so: until an arrow chooses a segment, the ring is the
            // only sign the bar has focus, and choosing one on arrival would step the rest of the page back.
            ContextStackBar(stack: stack,
                            lead: ContextStack.lead(hovered: hovered, focused: keyboard, filter: filter),
                            filter: filter, focusedPart: keyboard,
                            hovered: $hovered, activate: toggle)
                .focusable()
                .focused($barFocused)
                .onMoveCommand { direction in
                    let parts = stack.drawn.map(\.part)
                    switch direction {
                    case .left: focusedPart = ContextStack.moved(from: focusedPart, by: -1, in: parts, filter: filter)
                    case .right: focusedPart = ContextStack.moved(from: focusedPart, by: 1, in: parts, filter: filter)
                    default: break
                    }
                }
                .herdwayActivateKeys { if let focusedPart { toggle(focusedPart) } }
                .onExitCommand { filter = nil }
                // The step back and forward eases, here and in the legend only: the table's rows change at once,
                // and nothing moves under Reduce Motion.
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: ContextStack.lead(hovered: hovered, focused: keyboard, filter: filter))
            legend(stack)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: ContextStack.lead(hovered: hovered, focused: keyboard, filter: filter))
            if let split = stack.mcpSplit { ContextStackMCPLine(split: split) }
            if !forecast.culledSkills.isEmpty {
                Label((forecast.skillUsageOrderUncertain == true ? "Estimated; usage order is uncertain. " : "") + "\(Format.count(forecast.culledSkills.count, "skill description")) dropped by the listing budget: \(forecast.culledSkills.prefix(6).joined(separator: ", "))\(forecast.culledSkills.count > 6 ? "…" : "")",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.critical)
            }
            if let filter { filterChip(filter, shown: rows.count) }
            // The rows on screen are the ones a lead's rows are looked for among (`rowIsDimmed`): handed every row, a
            // category whose rows were all past the collapse — the hook row, which has no size and sorts last — dimmed
            // all fourteen shown and left none standing out.
            let shown = showsAllRows ? rows : Array(rows.prefix(Self.collapsedRows))
            table(shown, visible: shown, lead: hovered ?? keyboard)
            if rows.count > Self.collapsedRows {
                Button(showsAllRows ? "Show the first \(Self.collapsedRows)" : "Show all \(rows.count) items") { showsAllRows.toggle() }
                    .buttonStyle(.inlineLink).font(.caption)
            }
        }
        // Another project or another agent is another stack: a filter or a focus kept from the last one would name
        // a category that may not be in this one.
        .onChange(of: forecast.key) {
            hovered = nil
            filter = nil
            focusedPart = nil
            showsAllRows = false
        }
        // A rescan of the same stack can drop a category (the only benched server removed): a filter on it dimmed
        // every segment and listed no rows, and a remembered focus filtered to a segment no longer drawn.
        // A chip exists for every segment, drawn or not; the arrows move between drawn ones only.
        .onChange(of: [stack.segments.map(\.part), stack.drawn.map(\.part)]) {
            let parts = Set(stack.segments.map(\.part)), drawn = Set(stack.drawn.map(\.part))
            if let current = filter, !parts.contains(.category(current)) { filter = nil }
            if let current = focusedPart, !drawn.contains(current) { focusedPart = nil }
            if let current = hovered, !parts.contains(current) { hovered = nil }
        }
        // Gaining focus chooses nothing (`ContextStack.moved`): a segment chosen before Tab moved away is forgotten.
        .onChange(of: barFocused) { _, focused in
            if !focused { focusedPart = nil }
        }
    }

    /// A click, Return or Space on a segment or a chip. Keyboard focus stays where the arrows left it: a click that
    /// moved it would keep a segment singled out after the click had cleared the filter.
    private func toggle(_ part: ContextStack.Part) {
        filter = ContextStack.toggled(filter, by: part)
    }

    // MARK: Header

    private func header(_ stack: ContextStack) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Text("Startup context").font(.herdwaySectionTitle).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if agents.count > 1 {
                    ViewThatFits(in: .horizontal) {
                        agentSwitcher.pickerStyle(.segmented).fixedSize()
                        agentSwitcher.pickerStyle(.menu).fixedSize()
                    }
                } else {
                    AgentBadge(agent: forecast.agent)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(FigureEmphasis.attributed(stack.headline, font: .body))
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                ContextStackInfo(forecast: forecast, stack: stack)
            }
        }
    }

    private var agentSwitcher: some View {
        Picker("Agent", selection: $agent) {
            ForEach(agents) { Text($0.displayName).tag($0) }
        }
        .labelsHidden()
        .controlSize(.small)
    }

    // MARK: Legend

    private func legend(_ stack: ContextStack) -> some View {
        let lead = ContextStack.lead(hovered: hovered, focused: barFocused ? focusedPart : nil, filter: filter)
        return FlowRow(spacing: 6, rowSpacing: 5) {
            ForEach(stack.segments) { segment in
                legendChip(segment, stack: stack, lead: lead)
            }
            if let caption = stack.onDemandCaption {
                Text(caption)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .help("Path-scoped rules and schemas behind tool search load when they are needed, so they are not in the bar.")
            }
        }
    }

    @ViewBuilder
    private func legendChip(_ segment: ContextStack.Segment, stack: ContextStack, lead: ContextStack.Part?) -> some View {
        let selected = filter.map(ContextStack.Part.category) == segment.part
        let label = HStack(spacing: 5) {
            ContextStackSwatch(part: segment.part, isEstimated: segment.isEstimated)
                .frame(width: 9, height: 9)
            Text(segment.part.category?.label ?? "Unattributed")
                .font(.caption.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? HerdwayTheme.accentText : Color.primary.opacity(0.88))
            Text(stack.figure(segment))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(selected ? HerdwayTheme.accentText : Color.secondary)
        }
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(selected ? HerdwayTheme.accent.opacity(0.12) : Color.clear, in: Capsule())
        .overlay { Capsule().strokeBorder(selected ? HerdwayTheme.accent.opacity(0.45) : Color.clear, lineWidth: 0.85) }
        .contentShape(Capsule())
        .opacity(lead == nil || lead == segment.part ? 1 : 0.42)
        .onHover { inside in
            if inside { hovered = segment.part } else if hovered == segment.part { hovered = nil }
        }
        .help(legendHelp(segment))
        if segment.part.category != nil {
            Button { toggle(segment.part) } label: { label }
                .buttonStyle(.plain)
                .herdwayLinkPointer()
                // A drawn segment is read, and pressed, in the bar; the chip beside it would be read twice. A
                // category with no size has no segment, so its chip is how VoiceOver reaches it.
                .accessibilityHidden(segment.isDrawn)
                .accessibilityLabel(stack.accessibilityLabel(segment))
                .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            label.accessibilityHidden(true)
        }
    }

    private func legendHelp(_ segment: ContextStack.Segment) -> String {
        switch segment.part {
        case .unattributed:
            // Said, not explained: the gap is the measurement less the estimates, and Herdway does not know which of
            // the two it is short in (`ContextForecast.unattributedStartup`, the Doctor's "not blamed on anything").
            return "Measured, and not attributed to any item listed."
        case .category(let category):
            let unknown = segment.unsized > 0 ? " \(Format.count(segment.unsized, "item")) of unknown size." : ""
            return (filter == category ? "Show every row." : "Show only \(category.label).") + unknown
        }
    }

    // MARK: Rows

    private func filterChip(_ category: ContextCategory, shown: Int) -> some View {
        HStack(spacing: 8) {
            Button { filter = nil } label: {
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous).fill(category.color).frame(width: 7, height: 7)
                    Text(category.label).font(.caption.weight(.semibold)).foregroundStyle(HerdwayTheme.accentText)
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(HerdwayTheme.accentText)
                }
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(HerdwayTheme.accent.opacity(0.12), in: Capsule())
                .overlay { Capsule().strokeBorder(HerdwayTheme.accent.opacity(0.45), lineWidth: 0.85) }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .herdwayLinkPointer()
            .help("Show every row")
            .accessibilityLabel("Remove filter: \(category.label)")
            Text("\(shown) of \(forecast.items.count)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }

    private func table(_ rows: [ContextItem], visible: [ContextItem], lead: ContextStack.Part?) -> some View {
        let inventory = model.inventory
        func dim(_ item: ContextItem) -> Double { ContextStack.rowIsDimmed(item.category, lead: lead, visible: visible) ? 0.35 : 1 }
        // Keep the initial widths compact. AppKit grows the text columns to fill wider panes.
        return Table(rows) {
            TableColumn("Category") { i in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous).fill(i.category.color).frame(width: 7, height: 7)
                    Text(i.category.label).font(.caption).lineLimit(1).help(i.category.label)
                }
                .opacity(dim(i))
            }.width(min: 80, ideal: 94, max: 150)
            TableColumn("Item") { i in
                itemCell(i, link: i.link.flatMap { $0.isListed(in: inventory) ? $0 : nil }).opacity(dim(i))
            }.width(min: 90, ideal: 112)
            TableColumn("≈Tokens") { i in
                Group {
                    if i.tokensUnknown {
                        // Not a zero: nothing sized it. The note beside it says why.
                        Text("—").foregroundStyle(.secondary).accessibilityLabel("size not known")
                    } else {
                        Text(Format.tokens(i.tokens)).foregroundStyle(i.deferred ? Color.secondary : Color.primary)
                    }
                }
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .opacity(dim(i))
            }.width(72).alignment(.numeric)
            TableColumn("Note") { i in
                let note = (i.deferred ? "deferred · " : "") + (i.note ?? "")
                Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(note).opacity(dim(i))
            }.width(min: 64, ideal: 88)
        }
        .tableFitsContent(rows: rows.count, sizing: .exact)
        .tableBleed()
    }

    @ViewBuilder
    private func itemCell(_ item: ContextItem, link: InventoryLink?) -> some View {
        if let link {
            Button { model.open(link) } label: {
                Text(item.label).font(.caption).lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.inlineLink)
            .help("Open in Inventory ▸ \(link.tab.title)")
            .accessibilityHint("Opens it in Inventory, \(link.tab.title)")
        } else {
            Text(item.label).font(.caption).lineLimit(1).truncationMode(.middle)
                .help(item.path.map(FS.abbreviate) ?? item.label)
        }
    }
}

// MARK: - The bar

/// The stack drawn: 18pt hatched estimates, the unattributed remainder, and a razor-sharp 2px vertical
/// measured-median datum pin with tabular callout directly below.
struct ContextStackBar: View {
    let stack: ContextStack
    /// The part singled out: it stays at full strength and the rest step back.
    let lead: ContextStack.Part?
    let filter: ContextCategory?
    /// The segment keyboard focus is on, while the bar has focus.
    let focusedPart: ContextStack.Part?
    @Binding var hovered: ContextStack.Part?
    let activate: (ContextStack.Part) -> Void

    static let barHeight: CGFloat = 18
    static let topOverhang: CGFloat = 4
    static let pinTail: CGFloat = 5
    static let captionHeight: CGFloat = 18

    var body: some View {
        GeometryReader { geo in
            let width = Double(geo.size.width)
            let placements = stack.layout(width: width)
            let markerX = stack.markerX(in: placements)
            let barShape = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
            ZStack(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(HerdwayTheme.inset)
                    ForEach(placements, id: \.part) { placement in
                        segment(placement)
                    }
                }
                .frame(width: geo.size.width, height: Self.barHeight)
                .clipShape(barShape)
                .overlay {
                    barShape.strokeBorder(HerdwayTheme.border.opacity(0.75), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location): hovered = ContextStack.part(at: Double(location.x), in: placements)
                    case .ended: hovered = nil
                    }
                }
                .offset(y: Self.topOverhang)
                if let focusedPart, let placement = placements.first(where: { $0.part == focusedPart }) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(HerdwayTheme.accent, lineWidth: 2)
                        .frame(width: placement.width + 5, height: Self.barHeight + 5)
                        .offset(x: placement.x - 2.5, y: Self.topOverhang - 2.5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                if let measured = stack.measured, let markerX {
                    marker(measured, x: markerX, width: width)
                } else if !placements.isEmpty {
                    Text(ContextStack.unmeasuredCaption)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width: geo.size.width, alignment: .trailing)
                        .offset(y: Self.topOverhang + Self.barHeight + Self.pinTail + 1)
                        .accessibilityLabel(ContextStack.unmeasuredLabel)
                }
            }
        }
        .frame(height: Self.topOverhang + Self.barHeight + Self.pinTail + Self.captionHeight + 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Startup context")
    }

    @ViewBuilder
    private func segment(_ placement: ContextStack.Placement) -> some View {
        if let segment = stack.segment(placement.part) {
            let filterable = placement.part.category != nil
            let selected = filter.map(ContextStack.Part.category) == placement.part
            ContextStackFill(part: placement.part, isEstimated: segment.isEstimated, phase: placement.x)
                .frame(width: placement.width, height: Self.barHeight)
                .opacity(lead == nil || lead == placement.part ? 1 : 0.30)
                .contentShape(Rectangle())
                .onTapGesture { activate(placement.part) }
                .offset(x: placement.x)
                .help(stack.accessibilityLabel(segment))
                .accessibilityElement()
                .accessibilityLabel(stack.accessibilityLabel(segment))
                .accessibilityAddTraits(filterable ? .isButton : [])
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityAction { activate(placement.part) }
        }
    }

    /// Razor-sharp 2px high-contrast vertical datum pin standing proud above and below the bar,
    /// with its tabular callout directly below aligned to whichever side has room.
    private func marker(_ measured: ContextStack.Measured, x: Double, width: Double) -> some View {
        let pinX = min(width - 2, max(0, x - 1))
        let right = x > width / 2
        let callout = HStack(spacing: 4) {
            Text("Measured median \(Format.tokens(measured.median))")
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.primary)
            Text("· \(Format.count(measured.sessions, "session"))")
                .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 1)
                .fill(Color.primary)
                .frame(width: 2, height: Self.topOverhang + Self.barHeight + Self.pinTail)
                .shadow(color: HerdwayTheme.canvas.opacity(0.85), radius: 1.5, x: 0, y: 0)
                .offset(x: pinX, y: 0)
            callout
                .frame(width: max(0, right ? min(width, x + 2) : max(0, width - max(0, x - 2))),
                       alignment: right ? .trailing : .leading)
                .offset(x: right ? 0 : max(0, x - 2),
                        y: Self.topOverhang + Self.barHeight + Self.pinTail + 2)
        }
        .frame(width: width, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ContextStack.markerLabel(measured))
        .accessibilityValue(stack.overcount.map { "the estimates run ≈\(Format.tokens($0)) above it" } ?? "")
    }
}

/// One segment's fill: hatched for an estimate, solid for a measurement, and for the unattributed remainder a
/// faint wash inside a dotted outline — something is there, and no item is named for it.
struct ContextStackFill: View {
    let part: ContextStack.Part
    let isEstimated: Bool
    var phase: Double = 0

    var body: some View {
        switch part {
        case .category(let category):
            if isEstimated {
                EstimateHatch(color: category.color, phase: phase)
            } else {
                Rectangle().fill(category.color)
            }
        case .unattributed:
            Rectangle().fill(Color.secondary.opacity(0.10))
                .overlay {
                    Rectangle().strokeBorder(Color.secondary.opacity(0.65), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                }
        }
    }
}

/// The legend's key for a segment: its fill, in small.
struct ContextStackSwatch: View {
    let part: ContextStack.Part
    let isEstimated: Bool
    var body: some View {
        ContextStackFill(part: part, isEstimated: isEstimated)
            .clipShape(RoundedRectangle(cornerRadius: 2.5, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// The MCP part in tools (RECORD_PLAN T94): "MCP tools · 3 sent, 41 deferred", marked the way every figure on the card
/// is (EXPERIENCE_PLAN §4.1) — a solid swatch and the word "measured" when a session's record decided every server,
/// hatched and "estimated" otherwise — and an ⓘ that says where the split came from. Under the legend, in the legend's
/// inset, because it describes the MCP segment the legend names; quiet, because a split is a fact, not a finding.
struct ContextStackMCPLine: View {
    let split: MCPToolSplit
    @State private var showing = false

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            HStack(spacing: 6) {
                ContextStackSwatch(part: .category(.mcpTools), isEstimated: !split.isMeasured)
                    .frame(width: 9, height: 9)
                Text(DeferredToolsCopy.line(split))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                Text(DeferredToolsCopy.provenance(split))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 5.5).padding(.vertical, 1.5)
                    .background(HerdwayTheme.surface, in: Capsule())
                    .overlay { Capsule().strokeBorder(HerdwayTheme.border, lineWidth: 0.75) }
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(DeferredToolsCopy.accessibilityLabel(split))
            Button { showing.toggle() } label: {
                Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .herdwayLinkPointer()
            .help(DeferredToolsCopy.source(split))
            .accessibilityLabel("Where this split comes from")
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                Text(DeferredToolsCopy.source(split))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(16).frame(width: 360, alignment: .leading)
                    .background(HerdwayTheme.surface)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(HerdwayTheme.inset, in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                .strokeBorder(HerdwayTheme.border.opacity(0.75), lineWidth: 0.75)
        }
    }
}

/// The ⓘ beside the sentence: the numbers behind it, one click away, with the estimator's own caveat.
struct ContextStackInfo: View {
    let forecast: ContextForecast
    let stack: ContextStack
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Image(systemName: "info.circle").font(.callout).foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .herdwayLinkPointer()
        .accessibilityLabel("About these numbers")
        .help("The numbers behind this")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            ContextStackInfoPanel(forecast: forecast, stack: stack)
        }
    }

    /// The popover's figures, each with what it is. Numbers with units and no caveat sentences: the one caveat is
    /// the estimator's, printed once under them.
    nonisolated static func rows(forecast: ContextForecast, stack: ContextStack) -> [(key: String, value: String)] {
        var rows: [(key: String, value: String)] = []
        if let measured = stack.measured {
            rows.append(("Measured", "\(Format.tokens(measured.median)) · median of \(Format.count(measured.sessions, "session"))"
                         + (forecast.measuredLatest.map { " · latest \(Format.tokens($0))" } ?? "")))
            rows.append(("Estimated", "≈\(Format.tokens(stack.identified)) · " + ContextStack.deltaText(estimate: stack.identified, measured: measured.median)))
        } else {
            rows.append(("Measured", "no sessions with a first-turn count"))
            rows.append(("Estimated", "≈\(Format.tokens(stack.identified))"))
        }
        if let unattributed = stack.segment(.unattributed) { rows.append(("Unattributed", "≈\(Format.tokens(unattributed.tokens))")) }
        if forecast.contextWindow > 0 {
            let start = stack.measured?.median ?? stack.identified
            rows.append(("Context window", (stack.measured == nil ? "≈" : "")
                         + "\(Format.percent(Double(start) / Double(forecast.contextWindow))) of \(Format.tokens(forecast.contextWindow))"))
        }
        if let caption = stack.onDemandCaption { rows.append(("Not in the bar", caption)) }
        return rows
    }
}

/// What the ⓘ opens: the figures, then the estimator's caveat.
struct ContextStackInfoPanel: View {
    let forecast: ContextForecast
    let stack: ContextStack

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Eyebrow(text: "Preflight breakdown", tint: .secondary)
            ForEach(Array(ContextStackInfo.rows(forecast: forecast, stack: stack).enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(row.key).font(.callout).foregroundStyle(.secondary).frame(width: 112, alignment: .leading)
                    Text(row.value).font(.herdwayMono).fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider().padding(.vertical, 2)
            NoteText(note: ScreenNote.estimatorAccuracy)
        }
        .textSelection(.enabled)
        .padding(18).frame(width: 400, alignment: .leading)
        .background(HerdwayTheme.surface)
    }
}
