import SwiftUI
import Charts

struct OverviewView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var metric: DailyTokensChart.Metric = .tokens
    @State private var showCoverage = false
    nonisolated static let usageAnchor = "overview-usage"
    enum Page: String, CaseIterable {
        case now = "Now"
        case usage = "Usage"
        case quotas = "Quotas"

        var title: String { HerdwayL10n.string(rawValue) }

        static func target(for anchor: String) -> Page {
            switch anchor {
            case OverviewVerdict.quotaCardAnchor: .quotas
            case OverviewView.usageAnchor: .usage
            default: .now
            }
        }
    }

    @State private var page: Page

    init(workspaceDetailsInitiallyOpen: Bool = false) {
        _page = State(initialValue: workspaceDetailsInitiallyOpen ? .usage : .now)
    }

    /// The summary, current work, and reminders share one scroll position. Historical costs and
    /// per-window attribution have their own pages and are only built on demand.
    enum Slot: String, CaseIterable, Sendable {
        case greeting, rightNow, insights, recent, guide, quota, agents, tiles, shortcuts, coverage, week, chart, consumers, warnings
    }
    static func slots(for page: Page) -> [Slot] {
        switch page {
        case .now: [.greeting, .rightNow, .insights, .recent, .warnings, .guide]
        case .quotas: [.quota]
        case .usage: [.agents, .tiles, .coverage, .week, .chart, .consumers, .shortcuts]
        }
    }
    static let bodyOrder = [Page.now, .quotas, .usage].flatMap { slots(for: $0) }

    /// Keep space for incoming evidence during a scan; omit empty analytics after a completed scan.
    private var showSessionAnalytics: Bool {
        model.state(.sessions, hasValue: !model.sessions.sessions.isEmpty) != .empty
    }

    private var hasInventoryContent: Bool {
        let inv = model.inventory
        return !inv.skills.isEmpty || !inv.subagents.isEmpty || !inv.commands.isEmpty
            || !inv.instructionFiles.isEmpty || !inv.hooks.isEmpty || !inv.mcpServers.isEmpty
            || !inv.plugins.isEmpty || !inv.projects.isEmpty
    }

    private var showQuota: Bool {
        !model.quota.windows.isEmpty || model.state(.quota, hasValue: false) == .scanning
            || model.agentsForQuota.contains { $0.cachesQuotaLocally || $0 == .antigravity }
    }

    /// The usage page may still have shortcuts when there is no session history.
    private var showWorkspaceDetails: Bool {
        showSessionAnalytics || !model.inventory.skills.isEmpty || !model.inventory.subagents.isEmpty
            || !model.inventory.mcpServers.isEmpty || model.liveSessionCount > 0
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if page == .now { greeting }
                    VStack(alignment: .leading, spacing: 18) {
                        if page == .now && (model.noticesAreBlocked || model.availability.interval != nil || model.availability.autoLoginShown) {
                            AvailabilityView()
                        }
                        if model.hasLanded(.sessions), let health = model.overviewSourceHealth {
                            sourceHealthNotice(health)
                        }
                        if page == .usage {
                            PageHeader(title: "Usage by agent", symbol: "chart.bar.xaxis") {}
                                .id(Self.usageAnchor)
                            if !showWorkspaceDetails { noSessionGuide }
                        }
                        ForEach(Self.slots(for: page).filter { $0 != .greeting }, id: \.self) { slot in
                            slotView(slot, proxy)
                        }
                    }
                    .padding(.horizontal, Metrics.pagePadding)
                    .padding(.top, page == .now ? 14 : 22)
                    .padding(.bottom, 32)
                    .frame(maxWidth: Metrics.readableWidth)
                    .frame(maxWidth: .infinity)
                }
            }
            .id(page)
            .task(id: "\(page.rawValue)|\(model.overviewAnchorRequest ?? "")|\(watchingColdScan)") {
                guard let anchor = model.overviewAnchorRequest else { return }
                let target = Page.target(for: anchor)
                if page != target {
                    page = target
                    return // the new scroll view consumes the anchor after it mounts
                }
                if anchor == QuickStartCard.anchor && watchingColdScan { return }
                await Task.yield()
                guard !Task.isCancelled, model.overviewAnchorRequest == anchor else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    proxy.scrollTo(anchor, anchor: .top)
                }
                model.overviewAnchorRequest = nil
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Picker("Overview page", selection: $page) {
                    ForEach(Page.allCases, id: \.self) { tab in Text(tab.title).tag(tab) }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 252)
            }
        }
        .onChange(of: model.preferences.showEstimatedCosts) { _, show in
            if !show { metric = .tokens }
        }
        .onAppear { model.setOverviewVisible(true) }
        .onDisappear { model.setOverviewVisible(false) }
    }

    /// The live conclusions are the first content on the page. Each opens its source; the longer measurement
    /// and its limits are available in place when someone wants to check the conclusion.
    @ViewBuilder
    private func slotView(_ slot: Slot, _ proxy: ScrollViewProxy) -> some View {
        switch slot {
        case .greeting:
            greeting
        case .rightNow: rightNow
        case .insights: insights(proxy).id(OverviewVerdict.verdictAnchor)
        case .recent:
            if !watchingColdScan && !emptyWorkspace { workAndLimits }
        case .guide:
            if model.preferences.showQuickStart && !watchingColdScan {
                QuickStartCard().id(QuickStartCard.anchor)
            }
        case .quota:
            quotaCard.id(OverviewVerdict.quotaCardAnchor)
        case .agents:
            if showSessionAnalytics { agentStrip }
        case .tiles:
            if showSessionAnalytics { tiles }
        case .shortcuts:
            if showWorkspaceDetails {
                shortcuts
            }
        case .coverage: coverageStrip
        case .week:
            if showSessionAnalytics { weekCard }
        case .chart:
            if showSessionAnalytics { chartCard }
        case .consumers:
            if showSessionAnalytics { consumersCard }
        case .warnings:
            if !model.inventory.warnings.isEmpty {
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.inventory.warnings, id: \.self) {
                            Text($0).font(.callout).foregroundStyle(.critical).textSelection(.enabled)
                        }
                    }
                } label: {
                    Label("Configuration warnings", systemImage: "exclamationmark.triangle").foregroundStyle(.critical)
                }
            }
        }
    }

    private var watchingColdScan: Bool { model.coldStart != nil && !model.hasLanded(.doctor) }

    private var noSessions: Bool {
        model.state(.sessions, hasValue: !model.sessions.sessions.isEmpty) == .empty && model.overviewSourceHealth == nil
    }

    private var emptyWorkspace: Bool {
        noSessions && !model.inventory.agents.contains(where: \.homeExists) && !hasInventoryContent
    }

    @ViewBuilder private var rightNow: some View {
        if watchingColdScan {
            ScanChecklist()
        } else if emptyWorkspace {
            SupportedAgentsCard()
        } else if noSessions {
            noSessionGuide
        }
    }

    private var workAndLimits: some View {
        let showDoctor = !(noSessions && model.findings.isEmpty && model.hasLanded(.doctor))
        return WorkColumns {
            VStack(alignment: .leading, spacing: 20) {
                LiveNowCard()
                RecentWork()
                WorkNotesSuggestion()
            }
            if showQuota || showDoctor {
                VStack(alignment: .leading, spacing: 20) {
                    if showQuota { RunwayCard { page = .quotas } }
                    if showDoctor { NextUpCard() }
                }
            }
        }
    }

    // MARK: Insights

    /// Each finding opens its source. The info button explains how it was measured.
    @ViewBuilder
    private func insights(_ proxy: ScrollViewProxy) -> some View {
        let sentences = model.verdict.sentences.filter { $0.topic != .quota }
        if !watchingColdScan && (!sentences.isEmpty || showSessionAnalytics) {
            VStack(alignment: .leading, spacing: 6) {
                if sentences.isEmpty {
                    switch model.state(.doctor, hasValue: !model.verdict.isEmpty) {
                    case .value: EmptyView()
                    case .scanning:
                        Label(ScanCopy.scanning(model.verdictPendingPhase), systemImage: "hourglass")
                            .font(.callout).foregroundStyle(.secondary)
                    case .empty:
                        Label(OverviewEmptyCopy.verdict(installed: model.inventory.agents.filter(\.homeExists).map(\.kind)),
                              systemImage: "text.magnifyingglass")
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !sentences.isEmpty {
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(Array(sentences.enumerated()), id: \.element.id) { index, sentence in
                            if index > 0 { Divider() }
                            InsightRow(sentence: sentence, tint: Self.tint(sentence.topic), label: Self.topicLabel(sentence.topic)) {
                                open(sentence.destination, proxy)
                            }
                        }
                    }
                    .noteHelp(ScreenNote.verdictProvenance)
                    Divider().padding(.top, 7)
                }
            }
        }
    }

    private func sourceHealthNotice(_ health: OverviewSourceHealth) -> some View {
        Button { model.navigate(to: .sessions) } label: {
            HStack(alignment: .top, spacing: 12) {
                IconTile(symbol: "exclamationmark.triangle", tint: .caution, size: 32)
                VStack(alignment: .leading, spacing: 5) {
                    Text(health.title).font(.callout.weight(.semibold)).foregroundStyle(.primary)
                    Text(health.detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Label("Review coverage", systemImage: "arrow.up.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(HerdwayTheme.accentText)
                    .fixedSize()
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(WorkspaceSurface(radius: Metrics.tileRadius))
            .contentShape(RoundedRectangle(cornerRadius: Metrics.tileRadius))
        }
        .buttonStyle(.plain)
        .help(health.reasons.joined(separator: "\n"))
        .accessibilityLabel("\(health.title). \(health.detail) Review source coverage in Sessions")
    }

    private var noSessionGuide: some View {
        let installed = model.inventory.agents.filter(\.homeExists).map(\.kind)
        let action = OverviewEmptyCopy.action(installed: installed, hasInventory: hasInventoryContent)
        return Button { model.navigate(to: action.destination) } label: {
            HStack(alignment: .center, spacing: 16) {
                IconTile(symbol: action.symbol, tint: .accentColor, size: 42)
                VStack(alignment: .leading, spacing: 6) {
                    Text(action.heading).font(.headline).foregroundStyle(.primary)
                    Text(OverviewEmptyCopy.verdict(installed: installed))
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Label(action.title, systemImage: "arrow.up.right")
                    .font(.callout.weight(.semibold)).foregroundStyle(HerdwayTheme.accentText)
                    .fixedSize()
            }
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
            .contentShape(RoundedRectangle(cornerRadius: Metrics.cardRadius))
        }
        .buttonStyle(CardButtonStyle(tint: .accentColor, radius: Metrics.cardRadius))
        .accessibilityLabel("\(action.heading). \(OverviewEmptyCopy.verdict(installed: installed)) \(action.title)")
    }

    /// A solid backing keeps text readable independently of the artwork and appearance.
    private var greeting: some View {
        let now = Date()
        let title = OverviewGreeting.title(at: now, fullName: NSFullUserName())
        let waiting = LiveStateCopy.headline(waiting: model.waitingForYou)
        let paper = Color(light: 0xFFEFDA, dark: 0x101329)
        return GeometryReader { bounds in
            let width = bounds.size.width
            let artWidth = min(width, 820)
            ZStack(alignment: .leading) {
                paper
                Image("HerdwayRange")
                    .resizable().interpolation(.high).scaledToFill()
                    .frame(width: artWidth, height: bounds.size.height)
                    .clipped()
                    .mask(LinearGradient(stops: [
                        .init(color: .clear, location: 0.02),
                        .init(color: .black, location: 0.40)
                    ], startPoint: .leading, endPoint: .trailing))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 7) {
                    Text(title)
                        .font(.system(size: width < 900 ? 31 : 37, weight: .semibold, design: .serif))
                        .tracking(-0.8).lineLimit(1).minimumScaleFactor(0.72)
                        .accessibilityAddTraits(.isHeader)
                    if let waiting {
                        Button { model.navigate(to: .runtime) } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "hand.raised.fill")
                                Text(waiting).lineLimit(1).truncationMode(.middle)
                                Image(systemName: "arrow.up.right").font(.caption.weight(.semibold))
                            }
                        }
                        .buttonStyle(.plain).help(waiting + ". Open Live Runtime")
                        .accessibilityLabel(waiting + ". Open Live Runtime")
                    } else {
                        Text(now.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                            .font(.body.weight(.medium))
                    }
                    let agents = model.hasLanded(.sessions) ? model.activeAgents : model.installedAgents
                    if !agents.isEmpty {
                        AgentOrbit(agents: agents.map(\.kind)).padding(.leading, -2)
                    }
                }
                .foregroundStyle(Color(light: 0x231E25, dark: 0xFFF4DC))
                .frame(width: max(180, width - artWidth * 0.63 - 32), alignment: .leading)
                .padding(.leading, Metrics.pagePadding)
            }
        }
        .frame(height: 142)
    }

    private static func topicLabel(_ topic: OverviewVerdict.Sentence.Topic) -> String {
        switch topic {
        case .time: "Time"
        case .tokens: "Context"
        case .quota: "Capacity"
        case .stops: "Interruptions"
        }
    }

    private static func tint(_ topic: OverviewVerdict.Sentence.Topic) -> Color {
        switch topic {
        case .time: .info
        case .tokens: .caution
        case .quota: .violet
        case .stops: .violet
        }
    }

    private func open(_ destination: OverviewVerdict.Destination, _ proxy: ScrollViewProxy) {
        switch destination {
        case .section(let section):
            if section == .projects { model.projectPage = .activity }
            model.sectionRequest = section
        case .card(let id, _):
            if id == OverviewVerdict.quotaCardAnchor { page = .quotas; return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { proxy.scrollTo(id, anchor: .top) }
        case .sessions(let chip): model.openSessions(chip: chip)
        }
    }

    // MARK: Agents in use

    /// A card per agent you are actually using, and one line for the rest.
    private var agentStrip: some View {
        // `inventory` is assigned before `sessions` during a scan, so between those two phases every agent
        // has no indexed sessions and the collapsed line would assert it. The strip therefore waits on the
        // session index specifically, not on the scan as a whole: until that phase has landed, every
        // installed agent keeps its card.
        // Landed, with or without records: a Mac with no indexed session at all gets the one line too, rather
        // than a card per installed agent each saying it has none.
        let scanned = model.state(.sessions, hasValue: !model.sessions.sessions.isEmpty) != .scanning
        let active = scanned ? model.activeAgents : model.inventory.agents.filter(\.isInstalled)
        let line = scanned ? AgentStripCopy.line(quiet: model.quietAgents, absent: model.absentAgents) : nil
        return VStack(alignment: .leading, spacing: 10) {
            if !active.isEmpty {
                BalancedGrid(minimumItemWidth: 200, spacing: 12) {
                    ForEach(active) { agent in agentCard(agent) }
                }
            }
            if let line {
                Button { model.navigate(to: NavDestination(section: .agents, agentsTab: .installed)) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "ellipsis.circle")
                        Text(line)
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 4)
                .help("Every agent Herdway found is in the Agents section. Open it.")
            }
        }
    }

    private func agentCard(_ agent: AgentStatus) -> some View {
        let tally = model.tally(for: agent.kind)
        return Button {
            // The destination carries the tab: a window that last visited Switches would otherwise show
            // Switches, and the agent this card names would never be selected.
            model.agentRequest = agent.kind
            model.navigate(to: NavDestination(section: .agents, agentsTab: .installed))
        } label: {
            HStack(spacing: 12) {
                IconTile(symbol: agent.kind.symbol, tint: agent.kind.tileTint, size: 34, muted: !agent.isInstalled)
                VStack(alignment: .leading, spacing: 3) {
                    Text(agent.kind.displayName).font(.callout.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                    Text(agent.isInstalled ? agent.version.map { "v\($0)" } ?? "Installed" : "Not installed")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if tally.topLevel > 0 {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(tally.topLevel.formatted()).font(.system(size: 17, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                        Text(tally.topLevel == 1 ? "session" : "sessions").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(WorkspaceSurface(radius: Metrics.tileRadius))
        }
        .buttonStyle(CardButtonStyle(tint: agent.kind.tint, radius: Metrics.tileRadius))
        .help("\(agent.kind.displayName) · \(Format.count(tally.topLevel, "session")) · \(Format.count(tally.children, "spawned run")). Open agent details.")
        .accessibilityLabel("\(agent.kind.displayName), \(agent.isInstalled ? "installed" : "not installed"). Open details")
    }

    // MARK: The three measurements

    private var tiles: some View {
        let coverage = model.historyCoverage
        let totals = model.comparableTotals
        let startup = model.overviewStartup
        // The startup figure comes from the forecast; the two totals from the session index. Each tile asks
        // about its own phase, so the one that is ready stops waiting for the one that is not — and neither
        // says a number is missing while the phase that produces it has not run.
        let startupState = model.state(.forecast, hasValue: startup != nil)
        let totalsState = model.state(.sessions, hasValue: totals.usageRecorded > 0 || totals.usageUnrecorded > 0)
        // "Tokens · last 90 days" over a window nobody has measured yet: until the index lands, `commonDays`
        // is the placeholder the preferences asked for, not a depth any agent reported.
        let title: (String) -> String = { totalsState == .value ? coverage.tileTitle($0) : $0 }
        // One band of three rather than three cards: the three figures are read together — what a session
        // starts with, what the window used, what that would cost — and three bordered boxes of equal weight
        // said they were three unrelated things.
        return HStack(alignment: .top, spacing: 0) {
            MetricCell(title: startup.map { "Startup context · \($0.agent.shortName)" } ?? "Startup context",
                       value: startup.map { Format.tokens($0.measuredMedian) } ?? "—",
                       subtitle: startup.map { lead in
                           let sample = "\(Format.count(lead.projects, "project")) · measured first model request"
                           guard let split = lead.claudeSplit else { return sample }
                           let share = lead.contextWindow.map { "\(Format.percent(Double(lead.measuredMedian) / Double($0))) of \(Format.tokens($0))" }
                           // Without one window there is no share, and `sample` already says "measured".
                           return (share.map { "\($0) measured" } ?? sample) + " · ≈\(Format.tokens(split.yours)) named setup estimated"
                       } ?? (startupState == .scanning ? ScanCopy.scanning(.forecast) : "No first-turn context in the records Herdway could read"),
                       symbol: "square.stack.3d.up", tint: .caution) {
                           model.projectPage = .setup
                           model.sectionRequest = .projects
                       }
                .help("Explore startup context by project")
            MetricDivider()
            MetricCell(title: title("Tokens"), value: totalsState == .value ? totals.usageText : "—",
                       subtitle: totalsState == .scanning ? ScanCopy.scanning(.sessions)
                          : totalsState == .empty ? "No indexed sessions in the window"
                          : totals.usageRecorded == 0 ? "Token counters not recorded for these sessions"
                          : totals.usageCoverageText ?? (totals.childRuns > 0 ? "\(Format.tokens(totals.childUsage.total)) from \(Format.count(totals.childRuns, "spawned run")) · \(Format.tokens(totals.usage.output)) output"
                          : "\(Format.tokens(totals.usage.cacheRead)) cache reads · \(Format.tokens(totals.usage.output)) output"),
                       symbol: "number", tint: .info) { model.sectionRequest = .sessions }
            MetricDivider()
            MetricCell(title: title("API-rate cost"), value: totalsState != .value || totals.costAvailable == 0 ? "—" : model.preferences.showEstimatedCosts ? Format.usd(totals.cost) : "Hidden",
                       // The gate above is `state(.sessions, …)`, so this says what the session index is
                       // doing. Naming `.usage` here let the tile read "Computing usage…" after the usage
                       // phase had already landed.
                       subtitle: totalsState == .scanning ? ScanCopy.scanning(.sessions)
                          : totalsState == .empty ? "No indexed sessions to price"
                          : model.preferences.showEstimatedCosts ? costTileSubtitle(totals) : "Cost display is off in Settings",
                       symbol: "dollarsign", tint: .accentColor) { model.sectionRequest = .sessions }
        }
        .padding(6)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
    }

    private var shortcuts: some View {
        let needYou = model.needsYouCount
        let later = model.findingCounts[.whenYouHaveTime] ?? 0
        // Each of the four counts comes from a different phase, and each waits only for its own. The inventory
        // lands first, the runtime sample second, the doctor last; under the old single predicate all four
        // read "—  Scanning…" until the whole scan ended, several seconds after three of them were known.
        let inventory = model.state(.inventory, hasValue: !model.inventory.agents.isEmpty)
        // `hasLanded`, not `runtime.sampledAt`: reading the snapshot here would make the whole Overview a
        // dependent of a value that is replaced every two seconds.
        let runtime = model.state(.runtime, hasValue: model.hasLanded(.runtime))
        let doctor = model.state(.doctor, hasValue: model.hasLanded(.doctor))
        return BalancedGrid(minimumItemWidth: 200, spacing: 12, maxColumns: 4) {
            if showSessionAnalytics || !model.inventory.skills.isEmpty || !model.inventory.subagents.isEmpty {
                shortcut(.inventory(.skills), value: "\(model.inventory.skills.count)", detail: Format.count(model.inventory.subagents.count, "sub-agent"), tint: .caution, state: inventory, phase: .inventory)
            }
            // "enabled", said on the tile: the figure counts the enabled servers and the Inventory tab it
            // opens counts every configured one, so the two read as one number contradicting itself — a tile
            // saying "MCP Servers 1" over a tab headed "MCP Servers 2". Same rule as `measuredServerCount`.
            if showSessionAnalytics || !model.inventory.mcpServers.isEmpty {
                shortcut(.inventory(.mcp), value: "\(model.inventory.mcpServers.filter(\.enabled).count)", detail: "enabled · \(model.measuredServerCount) measured", tint: .info, state: inventory, phase: .inventory)
            }
            if showSessionAnalytics || model.liveSessionCount > 0 {
                shortcut(NavDestination(section: .runtime), value: "\(model.liveSessionCount)", detail: model.liveSessionCount == 1 ? "Live session" : "Live sessions", tint: .violet, state: runtime, phase: .runtime)
            }
            if showSessionAnalytics {
                shortcut(NavDestination(section: .doctor), value: "\(needYou)", detail: "\(needYou == 1 ? "needs" : "need") you · \(later) when you have time", tint: needYou > 0 ? .critical : .accentColor, state: doctor, phase: .doctor)
            }
        }
    }

    private func shortcut(_ destination: NavDestination, value: String, detail: String, tint: Color, state: DataState, phase: ScanPhase) -> some View {
        Button { model.navigate(to: destination) } label: {
            HStack(alignment: .center, spacing: 12) {
                IconTile(symbol: destination.symbol, tint: tint, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(destination.section == .runtime ? "Live now" : destination.title)
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(state == .scanning ? "—" : value)
                            .font(.herdwayMetric.monospacedDigit()).foregroundStyle(.primary)
                            .contentTransition(reduceMotion ? .identity : .numericText())
                            .animation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0), value: state == .scanning ? "—" : value)
                        Text(state == .scanning ? ScanCopy.scanning(phase) : detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(WorkspaceSurface(radius: Metrics.tileRadius))
        }
        .buttonStyle(CardButtonStyle(tint: tint, radius: Metrics.tileRadius))
        .accessibilityElement(children: .combine)
        .help("Open \(destination.title)")
    }

    /// The cost tile's error bar. Where the agent publishes its own total for a session, say how far Herdway's
    /// reading of the same session falls from it, rather than presenting the estimate as exact.
    private func costTileSubtitle(_ totals: ComparableTotals) -> String {
        var parts: [String] = []
        if totals.childRuns > 0 { parts.append("\(Format.usd(totals.childCost)) from spawned runs") }
        if let r = model.vendorReconciliation(since: model.historyCoverage.commonStart), abs(r.deltaFraction) >= 0.01 {
            let d = r.deltaFraction
            parts.append(String(format: "%.0f%% %@ the agent's own total on %@", abs(d) * 100, d < 0 ? "under" : "over", Format.count(r.sessions, "session")))
        } else if totals.childRuns == 0 {
            parts.append("estimate at public API prices")
        }
        if let unpriced = totals.unpricedText { parts.append(unpriced) }
        if totals.costUnavailable > 0 { parts.append("\(Format.count(totals.costUnavailable, "session")) \(totals.costUnavailable == 1 ? "has" : "have") no API-rate estimate") }
        return parts.joined(separator: " · ")
    }

    /// What each agent still holds, under the two totals that add them together.
    ///
    /// The tiles used to be titled with the window the preferences asked for while the data behind them was
    /// whatever each agent had not yet deleted. This says which it is, per agent, and names what the common
    /// window leaves out rather than dropping it in silence.
    @ViewBuilder
    private var coverageStrip: some View {
        // Every number in this strip is a fact about the session index, and `HistoryCoverage.build` falls back
        // to the *requested* window when no agent has contributed one — so before the index lands the strip
        // said "90-day shared window" as though it had measured one. Until then it is not drawn at all: this
        // is the working behind the two tiles, and there is no working to show yet.
        if model.state(.sessions, hasValue: !model.sessions.sessions.isEmpty) == .value {
            coverageStripBody
        }
    }

    private var coverageStripBody: some View {
        let coverage = model.historyCoverage
        return DisclosureGroup(isExpanded: $showCoverage) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(coverage.agents) { depth in
                    HStack {
                        AgentBadge(agent: depth.agent)
                        Text(depth.label).font(.caption)
                        Spacer()
                        Text(depth.coverageLabel).font(.caption).foregroundStyle(.secondary)
                    }.help(depth.detail)
                }
                Text(coverage.totalsSentence(model.comparableTotals))
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }.padding(.top, 10)
        } label: {
            HStack {
                // The tiles above used to carry this tooltip twice, once each; it explains the window the
                // strip is about, so it lives here, once, under them.
                Label("About these numbers", systemImage: "info.circle").font(.caption.weight(.medium))
                    .help(coverage.windowHelp(model.comparableTotals))
                Spacer()
                Text("\(coverage.commonDays)-day shared window · \(coverage.requestedDays) days requested")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .id("overview.coverage")
        .herdwayWell(radius: Metrics.tileRadius, padding: 14)
        .padding(.top, -12)
    }

    // MARK: Quota

    private var quotaCard: some View {
        let windows = model.quota.orderedWindows(at: model.quotaDisplayDate)
        return VStack(alignment: .leading, spacing: 12) {
            PageHeader(title: "Quota windows", subtitle: "Remaining capacity, reset times and session usage",
                       symbol: "gauge.with.dots.needle.67percent", tint: .positive) {
                SuiteBadge(project: .quotaPier)
            }
            if windows.isEmpty {
                RunwayCard(openAll: nil)
            } else {
                BalancedGrid(minimumItemWidth: 320, spacing: 16) {
                    ForEach(windows) { w in
                        QuotaWindowCard(window: w, now: model.quotaDisplayDate)
                    }
                }
            }
            if !model.quota.expiredWindows.isEmpty {
                NoteText(note: ScreenNote.quotaExpired(model.quota.expiredWindows.count,
                                                       names: model.quota.expiredWindows.joined(separator: ", ")))
                    .padding(.horizontal, 4)
            }
        }
    }

    // MARK: Your week (T77)

    /// Thirteen weeks of days beside at most three measured facts about the last seven. A day opens Sessions cut to
    /// it, and each fact that names a day or a session opens that. Nothing here ranks what anything cost.
    ///
    /// The calendar here takes no keyboard focus: a focusable view on this page is handed the window's first focus
    /// and the page scrolls to it (see `DailyTokensChart`). Each day is still a VoiceOver button, and the arrows
    /// work in Sessions, where the same calendar heads the table.
    @ViewBuilder
    private var weekCard: some View {
        let activity = model.activity
        switch model.state(.sessions, hasValue: !model.sessions.sessions.isEmpty && !activity.isEmpty) {
        case .scanning:
            Color.clear.frame(height: 170)
        case .empty:
            EmptyView()
        case .value:
            VStack(alignment: .leading, spacing: 12) {
                SectionHeading(title: ActivityCalendarCopy.weekTitle, symbol: "calendar", tint: .accentColor) {
                    Button { model.navigate(to: .sessions) } label: {
                        Label("Open Sessions", systemImage: "arrow.up.right")
                    }
                    .buttonStyle(.inlineLink).font(.caption.weight(.semibold))
                    .help("Every session, with this calendar over the table")
                }
                HStack(alignment: .top, spacing: 36) {
                    ActivityCalendarView(calendar: activity, keyboard: false) { model.openSessions(on: $0) }
                        // The readout under the grid gets a row of its own here; only the Sessions header, where
                        // the table needs the height, lets it sit in the margin.
                        .padding(.bottom, ActivityCalendarView.readoutHeight + 6)
                    Divider()
                    WeekFactsView(facts: activity.facts, calendar: activity.calendar,
                                  onDay: { model.openSessions(on: $0) },
                                  onSession: { model.openSession(id: $0) })
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // The divider runs the height of the taller side, and no further.
                .fixedSize(horizontal: false, vertical: true)
                .herdwayCard()
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: Charts and lists

    private var chartCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: "Daily usage by agent", symbol: "chart.bar.xaxis", tint: .info) {
                if model.preferences.showEstimatedCosts {
                    Picker("Chart metric", selection: $metric) {
                        Text("Tokens").tag(DailyTokensChart.Metric.tokens)
                        Text("Cost").tag(DailyTokensChart.Metric.cost)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 150)
                }
            }
            Group {
                // A chart with no data yet draws nothing at all rather than announcing an empty product: the
                // space is held so the page does not jump when the bars arrive, and no claim is made about
                // what is or is not indexed until the index has reported.
                switch model.state(.sessions, hasValue: !model.dailyPoints.isEmpty) {
                case .scanning: Color.clear.frame(height: 240)
                case .empty: EmptyHint(title: "No sessions indexed", detail: "Nothing from any agent inside the window Herdway can read.", symbol: "chart.bar").frame(height: 240)
                case .value:
                    // Every bar here is one agent on one day, so the chart is honest whatever the depths are.
                    // The rule marks where the tiles' common window starts: bars to the left of it belong to
                    // agents that still have that history, and not to the ones that have deleted it.
                    let coverage = model.historyCoverage
                    // Drawn whenever the tiles above leave records out, which happens without the agents
                    // differing too: one agent whose retention is shorter than the window excludes its own.
                    let excluded = model.comparableTotals.excludedRecords > 0
                    DailyTokensChart(points: model.dailyPoints, metric: metric,
                                     boundary: coverage.agentsDiffer || excluded ? (coverage.commonStart, "\(coverage.commonDays)-day common window") : nil)
                        .frame(height: 240)
                    if model.comparableTotals.usageUnrecorded + model.comparableTotals.usagePartial > 0 {
                        Text("Token bars include recorded counters only. An absent counter is not a zero-use day.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .herdwayCard()
        }
        .frame(maxWidth: .infinity)
    }

    /// This card ranks tools across every agent — Claude Code's `Bash` and `Read` against Codex's `exec` —
    /// so it is a cross-agent number and takes the same window the two tiles do. Over the requested window it
    /// was ranking 30 days of one agent against 90 of the other, and the ranking itself is what the card is.
    private var consumersCard: some View {
        let coverage = model.historyCoverage
        let rows = model.toolOutputTotals(since: coverage.commonStart)
        let images = model.imageResultTotals(since: coverage.commonStart)
        let sum = max(1, rows.reduce(0) { $0 + $1.tokens })
        return VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: "Where tool output goes", symbol: "arrow.down.doc", tint: .caution) {
                // Same rule as the strip: the window is a measured depth only once the index has said so.
                Text(model.state(.sessions, hasValue: !model.sessions.sessions.isEmpty) == .value ? "last \(Format.count(coverage.commonDays, "day"))" : "")
                    .font(.caption).foregroundStyle(.secondary)
                    // The window itself is explained once, on the strip above that is about it. This says
                    // only why these rows need that window, which is a different fact.
                    .help("The same window as the two totals above, which the strip under them explains. These rows put one agent's tools beside another's, so they need the same period for both.")
            }
            .noteHelp(ScreenNote.toolCalibration(model.sessions.toolCalibration.label))
            VStack(alignment: .leading, spacing: 9) {
                switch model.state(.sessions, hasValue: !rows.isEmpty) {
                case .value: EmptyView()
                case .scanning: Text(ScanCopy.scanning(.sessions)).foregroundStyle(.secondary).font(.callout)
                case .empty: Text("No tool results indexed yet.").foregroundStyle(.secondary).font(.callout)
                }
                ForEach(Array(rows.prefix(8).enumerated()), id: \.element.id) { index, t in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text("\(index + 1)").font(.caption2.weight(.bold).monospacedDigit()).foregroundStyle(.tertiary)
                                .frame(width: 14, alignment: .trailing)
                            Text(t.tool).font(.callout.monospaced().weight(.medium)).lineLimit(1)
                            if t.isMCP {
                                Text("MCP").font(.herdwayEyebrow)
                                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                                    .background(HerdwayTheme.signal.opacity(0.12), in: Capsule()).foregroundStyle(HerdwayTheme.signal)
                            }
                            if t.images > 0 { Image(systemName: "photo").font(.caption2).foregroundStyle(.violet) }
                            Spacer()
                            Text(Format.count(t.calls, "call")).font(.caption).foregroundStyle(.secondary)
                            Text("≈\(Format.tokens(t.tokens)) tok").font(.caption.monospacedDigit())
                                .help(String(format: "%@ chars in %@ results at %.2f chars/token%@, plus %d tokens of framing each",
                                             t.chars.formatted(), t.results.formatted(), t.charsPerToken,
                                             t.isCalibratedForThisTool ? " measured for this tool" : " (overall ratio; too few pairs for this tool)",
                                             ToolTokenCalibration.framingTokensPerResult))
                            Text(Format.percent(Double(t.tokens) / Double(sum))).font(.caption.weight(.semibold).monospacedDigit()).frame(width: 44, alignment: .trailing)
                        }
                        MeterBar(value: Double(t.tokens) / Double(sum), tint: t.isMCP ? HerdwayTheme.signal : Color.info, height: 5)
                            .padding(.leading, 22)
                    }
                }
                if images.count > 0 {
                    Divider().padding(.vertical, 2)
                    // Not a slice of its own: these tokens are already inside the rows above, so this line says
                    // "of which" rather than showing a share that would push the column past 100 %.
                    HStack {
                        Label("of which images", systemImage: "photo").font(.caption).foregroundStyle(.violet)
                            .noteHelp(ScreenNote.imageTokens(withoutDimensions: images.withoutDimensions))
                        Spacer()
                        Text("\(images.count) returned").font(.caption).foregroundStyle(.secondary)
                        Text("≈\(Format.tokens(images.tokens)) tok").font(.caption.monospacedDigit())
                    }
                }
            }
            .herdwayCard()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - A figure in the band

/// One of the three measurements in the Overview's band: a tile, a title, the figure, and what it is made of.
private struct MetricCell: View {
    let title: String
    let value: String
    let subtitle: String
    let symbol: String
    let tint: Color
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 9) {
                    IconTile(symbol: symbol, tint: tint, size: 26)
                    Text(title).font(.callout.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.tertiary).opacity(hovered ? 1 : 0)
                }
                // A number that lands, landing: the dash a scan leaves in the tile rolls into the figure instead
                // of being swapped for it, and a rescan that moves the figure rolls it on.
                Text(value).font(Font.herdwayDisplay.monospacedDigit()).tracking(-0.8).lineLimit(1).minimumScaleFactor(0.6)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(reduceMotion ? nil : .snappy(duration: 0.35), value: value)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).help(subtitle)
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(hovered ? HerdwayTheme.surfaceHover.opacity(0.65) : .clear, in: RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .accessibilityElement(children: .combine)
    }
}

private struct MetricDivider: View {
    var body: some View {
        Rectangle().fill(HerdwayTheme.border.opacity(0.8)).frame(width: 1).padding(.vertical, 14)
    }
}

// MARK: - A quota window

struct QuotaWindowCard: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let window: QuotaWindow
    /// The instant every quota surface reads. It used to be this card's own `TimelineView`, one of three
    /// unsynchronised 30-second clocks, so the card and the menu bar could describe the same window at times
    /// half a minute apart. The model advances one clock; every surface takes it from there.
    let now: Date
    @State private var showAttribution = false
    var body: some View { content(at: now) }

    @ViewBuilder
    private func content(at now: Date) -> some View {
        let reading = QuotaReading(window: window, now: now)
        let runway = QuotaRunway(reading)
        let trend = model.quotaHistory.trend(for: window, at: now, activity: model.localActivity)
        // The rows, the ranking unit and the share rule together, so the row's percentage and the Overview's
        // verdict sentence about that same row cannot be percentages of two different totals.
        let burn = model.burn(in: window)
        // The vendor's own severity where it publishes one, the percentage otherwise. `QuotaWindow.severity`
        // holds that rule so the card and the Doctor cannot drift apart on the same window.
        let tint = reading.tint
        // When this window's limit stopped your sessions, from the agent's own record of the turn (T89) — and, beside
        // it, the other agent's cached window with its age (HANDOFF_PLAN T100): a reading, not advice.
        let limitEvents = model.recordedFacts.events(in: window, now: now)
        let limitLine = RecordCopy.limitReachedLine(limitEvents, now: now)
        let room = limitLine == nil ? nil : model.roomElsewhere(after: limitEvents, now: now)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                AgentBadge(agent: window.agent, compact: true)
                Text("\(window.label)" + (window.plan.map { " · \($0)" } ?? "")).font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .noteHelp(window.scopeLabel.map { ScreenNote.quotaScoped($0) })
                Spacer(minLength: 4)
                if window.isActive && !reading.hasReset && reading.isFresh {
                    HStack(spacing: 4) {
                        StatusLight(color: reading.inkTint, size: 5)
                        Text("active").font(.caption2.weight(.semibold))
                    }
                    .padding(.trailing, 6).padding(.leading, 1).padding(.vertical, 1)
                    .background(tint.opacity(0.14), in: Capsule()).foregroundStyle(reading.inkTint)
                    .help("\(window.agent.displayName) marks this the window currently in force")
                }
                RunwayInfo(reading: reading, runway: runway, trend: trend,
                           roomNote: room == nil ? nil : ScreenNote.roomElsewhere(on: .overview))
            }
            // The answer first — what is left, and whether that is faster or slower than an even pace — then
            // the picture it comes from. Every clause is a label `QuotaRunway` defines; the card adds none.
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(reading.percentLabel)
                        .font(Font.herdwayDisplay.monospacedDigit()).tracking(-0.9)
                        .foregroundStyle(reading.inkTint)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0), value: reading.percentLabel)
                    Text(runway.remaining == nil ? "" : runway.isOld ? "left \(runway.ageClause ?? "at the last reading")" : "left")
                        .font(.callout).foregroundStyle(.secondary)
                    if runway.isOld {
                        Image(systemName: "clock").font(.caption).foregroundStyle(.secondary)
                            .help("An old reading: \(reading.cacheLabel.lowercased()). No pace is shown until \(window.agent.displayName) writes a new one.")
                    }
                }
                if let refill = model.quotaHistory.shownRefill(for: reading, runway: runway) {
                    Label(refill.sentence, systemImage: "arrow.clockwise").font(.callout.weight(.medium))
                        .foregroundStyle(Color.positive)
                } else if let line = runway.paceLine {
                    Text(line).font(.callout.weight(.medium)).foregroundStyle(runway.tone.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text([runway.resetClause.map { $0.prefix(1).uppercased() + $0.dropFirst() }, runway.isOld ? nil : runway.ageClause]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                if let line = limitLine {
                    Label(line, systemImage: "pause.circle").font(.caption).foregroundStyle(.secondary)
                        .help(RecordCopy.limitReachedHelp)
                    // Not selectable, so the merged element below still reads it — after the limit it stands beside.
                    if let room {
                        Label(room, systemImage: "gauge.with.dots.needle.33percent").font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .noteHelp(ScreenNote.roomElsewhere(on: .overview))
                    }
                }
            }
            .accessibilityElement(children: .combine)
            RunwayChart(trend: trend, reading: reading, runway: runway, tint: tint)
                .padding(.vertical, 2)
            if let jump = trend.jump {
                QuotaJumpLine(jump: jump, now: now)
            }
            if runway.isOld || runway.state == .noReading, let url = window.agent.quotaUsageURL {
                // A button, not a caption link: for an old reading, the provider's page is the next step.
                Link(destination: url) {
                    Label(window.agent.quotaUsageLinkTitle, systemImage: "arrow.up.right")
                }
                .buttonStyle(.bordered).controlSize(.small)
                .help(window.agent == .antigravity ? "How to check account limits in Antigravity." : "Open \(window.agent.displayName)'s usage page. Opening it does not refresh the local reading.")
            }
            // A limit family is a label and stays; the scoped caveat is an explanation and moves to the
            // title's hover, beside the name it qualifies.
            if let q = window.qualifier, window.scopeLabel == nil {
                Text("Limit family: \(q)").font(.caption2).foregroundStyle(.secondary)
            }
            if let b = window.creditsText {
                Text(b).font(.caption2).foregroundStyle(.secondary)
            }
            if let n = window.note, !n.isEmpty { Text(n).font(.caption2).foregroundStyle(.caution) }
            // Pushes the breakdown to the foot of the card, so across a row of equal-height cards the four
            // disclosures sit on one line.
            Spacer(minLength: 0)
            Divider().padding(.vertical, 2)
            DisclosureGroup("Session breakdown", isExpanded: $showAttribution) {
                VStack(alignment: .leading, spacing: 8) {
            if burn.isEmpty {
                Text(burn.windowStartKnown ? "No indexed sessions inside this window." : "Window start unknown; cannot attribute sessions.").font(.caption2).foregroundStyle(.secondary)
            } else {
                // The three counts come from `QuotaBurn`, which owns their wording: a row rooted by a run whose
                // session started before the window is neither a session nor one of the runs those sessions
                // spawned, and without naming it the caption's parts do not add up to the rows on screen. The
                // Doctor's finding prints the same clauses, so a window with nothing spawned cannot say
                // "including the 0 runs they spawned" there and nothing at all here.
                Text(burn.sessionsClause + " · " + burn.tokenTotalText
                     + burn.spawnedClause + burn.carriedOverClause).font(.caption2).foregroundStyle(.secondary)
                // The unit the rows are ranked and divided by, said before the rows. Where every record inside
                // the window carries a model Herdway has a published price for, the share is the share of what
                // the window cost at those rates; where one does not, it is the share of the raw token sum, and
                // the sentence changes with it rather than the number changing silently.
                Text(burn.rankingSentence)
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(burn.rows.prefix(3)) { r in
                    HStack(spacing: 6) {
                        Text(r.session.projectLabel).font(.caption2.weight(.medium)).lineLimit(1)
                        Text(r.label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        if r.childCount > 0 { Text("+\(r.childCount)↳").font(.caption2).foregroundStyle(.secondary).help("\(Format.count(r.childCount, "spawned run")), at any depth") }
                        Spacer()
                        // The raw total beside the share, always: the share answers "how much of the window",
                        // the tokens answer "how big was it", and the two are different questions.
                        Text(r.tokenText).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        Text(burn.shareText(r)).font(.caption2.monospacedDigit())
                    }
                }
            }
                }.padding(.top, 6)
            }.font(.caption)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .hoverCard(tint: tint, radius: Metrics.cardRadius)
    }
}

/// What the Overview says when a scan has finished and there is nothing to measure.
///
/// History and measured usage have different coverage: Cursor's local desktop conversations can be indexed
/// and searched even when they record no token counters.
///
/// The caller passes agents with local state, not binaries merely found on PATH. A Cursor-only user can have
/// other CLIs installed on the Mac without ever using them; those binaries do not make Claude/Codex sessions
/// or quota available in this home.
enum OverviewEmptyCopy {
    struct Action {
        let heading: String
        let title: String
        let symbol: String
        let destination: SidebarSection
    }

    static func action(installed: [AgentKind], hasInventory: Bool) -> Action {
        if hasInventory {
            return Action(heading: HerdwayL10n.string("Your setup is in view"),
                          title: HerdwayL10n.string("Explore inventory"),
                          symbol: "square.stack.3d.up", destination: .inventory)
        }
        if !installed.isEmpty {
            return Action(heading: HerdwayL10n.string("Ready for your first session"),
                          title: HerdwayL10n.string("See agents"),
                          symbol: "cpu", destination: .agents)
        }
        return Action(heading: HerdwayL10n.string("Welcome to Herdway"),
                      title: HerdwayL10n.string("See supported agents"),
                      symbol: "cpu", destination: .agents)
    }

    static func verdict(installed: [AgentKind]) -> String {
        if installed == [.cursor] {
            return "No local Cursor conversations indexed yet. Use Cursor in a project, then refresh. Herdway reads desktop conversation history from this Mac; token counts and quota are unavailable."
        }
        let readable = installed.filter(\.sessionsReadable)
        let unreadable = installed.filter { !$0.sessionsReadable }
        if !readable.isEmpty {
            return "No sessions indexed yet. Use \(Format.list(readable.map(\.displayName), conjunction: "or")) in a project, then refresh."
        }
        if !unreadable.isEmpty {
            return "\(Format.list(unreadable.map(\.displayName))) keeps its sessions where Herdway cannot read them. "
                + "Herdway can still inspect its MCP servers, rules and skills in Inventory."
        }
        return "No local agent records yet. Use a supported coding agent in a project, then refresh to see its sessions and setup."
    }
}
