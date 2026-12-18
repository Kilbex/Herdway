import Testing
import SwiftUI
import AppKit
@testable import Herdway

// MARK: - The redesigned surfaces, populated, laid out and rendered for review
//
// The layout suites that came before this one render each screen from a nearly empty model, which is what a first
// scan looks like and what they exist to hold. A redesign has to be judged on a working day instead: three
// conclusions, four quota windows with their history, a Doctor with findings at every severity, agents in use and
// sessions live. This builds that model from fixtures — nothing is read from the Mac running the suite — lays each
// surface out at the sizes it opens at, in both appearances, and asserts it fits. With `HERDWAY_UI_REVIEW_DIR` set,
// each is written out as a PNG beside the other suites' renders.

private let reviewNow = Date(timeIntervalSince1970: 1_790_280_000)   // a fixed evening, so the greeting is stable

@MainActor
func designModel() -> AppModel {
    let model = AppModel()
    model.lastRefresh = reviewNow
    model.quotaDisplayDate = reviewNow
    for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
    model.inventory.agents = [
        AgentStatus(kind: .claude, homeExists: true, cliPath: "/usr/local/bin/claude", version: "2.1.280", homePath: "/fixture/.claude",
                    dataSizeBytes: 1_800_000_000, lastActivity: reviewNow.addingTimeInterval(-600)),
        AgentStatus(kind: .codex, homeExists: true, cliPath: "/usr/local/bin/codex", version: "0.155.0", homePath: "/fixture/.codex",
                    dataSizeBytes: 2_400_000_000, lastActivity: reviewNow.addingTimeInterval(-3_600)),
        AgentStatus(kind: .antigravity, homeExists: true, cliPath: "/usr/local/bin/agy", version: "1.2.14", homePath: "/fixture/.gemini/config",
                    dataSizeBytes: 12_000_000, lastActivity: reviewNow.addingTimeInterval(-86_400 * 3)),
        AgentStatus(kind: .cursor, homeExists: true, cliPath: nil, version: nil, homePath: "/fixture/.cursor",
                    dataSizeBytes: 40_000_000, lastActivity: nil),
    ]
    var claude = AgentSessionTally(); claude.records = 530; claude.topLevel = 412; claude.children = 118; claude.tokens = 1_200_000_000
    var codex = AgentSessionTally(); codex.records = 240; codex.topLevel = 186; codex.children = 54; codex.tokens = 880_000_000
    var antigravity = AgentSessionTally(); antigravity.records = 9; antigravity.topLevel = 9; antigravity.tokens = 1_400_000

    let windows = [
        designWindow(.codex, label: "Weekly", used: 49, resetIn: 5 * 86_400 + 22 * 3_600, length: 604_800, active: true, plan: "pro"),
        designWindow(.claude, label: "7-day", used: 72, resetIn: 3 * 86_400 + 3 * 3_600, length: 604_800),
        designWindow(.claude, label: "7-day · Fable", used: 36, resetIn: 3 * 86_400 + 3 * 3_600, length: 604_800, scope: "Fable"),
        designWindow(.claude, label: "5-hour", used: 2, resetIn: 3 * 3_600 + 900, length: 18_000),
    ]
    model.quota.windows = windows
    var history = QuotaHistorySnapshot()
    for w in windows {
        guard let start = w.windowStart else { continue }
        let elapsed = reviewNow.timeIntervalSince(start)
        history.series[w.id] = (0..<48).map { i in
            let t = Double(i) / 47
            // A working pattern: flat nights, steeper days, ending on the current reading.
            let used = w.usedPercent * pow(t, 1.35) + (i.isMultiple(of: 7) ? 0.6 : 0)
            return QuotaSample(window: w.id, at: start.addingTimeInterval(elapsed * t), usedPercent: min(w.usedPercent, used), resetsAt: w.resetsAt)
        }
        history.firstSeen[w.id] = start
    }
    model.applyDesignFixtureForTesting(tallies: [.claude: claude, .codex: codex, .antigravity: antigravity], liveSessions: 3, history: history)
    model.refreshMenuQuota()

    var totals = ComparableTotals()
    totals.usage = TokenUsage(input: 42_000_000, output: 9_600_000, cacheRead: 1_780_000_000)
    totals.cost = 16_255
    // The Overview now omits session analytics after a completed empty scan. This is a working-day fixture,
    // so give it the record and startup lead those visible analytics are meant to represent.
    model.sessions.sessions = [SessionRecord(agent: .claude, sessionId: "design", projectPath: "/code/atlas-web",
                                             title: "Design fixture", firstPrompt: "Review the workspace",
                                             startedAt: reviewNow.addingTimeInterval(-3_600), endedAt: reviewNow,
                                             models: ["claude-opus"], usage: totals.usage, costEstimate: totals.cost,
                                             turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                                             skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                                             firstTurnContextTokens: 37_900, lastContextTokens: 40_000,
                                             contextWindow: 1_000_000, transcriptPath: "/fixture/design.jsonl",
                                             transcriptBytes: 1024, cliVersion: nil, gitBranch: nil,
                                             isSubagent: false, source: nil, resumeCommand: nil)]
    model.comparableTotals = totals
    model.overviewStartup = OverviewStartup(agent: .claude, measuredMedian: 37_900, projects: 3,
                                             contextWindow: 1_000_000, claudeSplit: (36_700, 1_200))
    model.verdict = OverviewVerdict.build(
        latency: [breakdown("/code/orbit-cli", api: 0, tool: 0, wall: 6_536, hookMs: 10_547, hookCount: 405, apiKeyPresent: false),
                  breakdown("/code/atlas-web", api: 8_600, tool: 1_400, hookMs: 60, hookCount: 4),
                  breakdown("/code/ledger-api", api: 7_900, tool: 2_100)],
        startupMedian: 37_900, startupSplit: (36_700, 1_200), contextWindow: 1_000_000,
        totals: totals, commonDays: 30, quota: QuotaSnapshot(windows: windows, readAt: reviewNow),
        spender: nil, now: reviewNow)

    // Thirteen weeks for the Overview's Your week (T77): Claude Code back 30 days, Codex the whole window, Copilot
    // days with no token counter. Set directly, so the fixture's other numbers are untouched.
    model.activity = ActivityFixtures.workingCalendar(now: reviewNow)

    model.dailyPoints = (0..<30).flatMap { day -> [DailyTokensChart.Point] in
        let date = Calendar.current.startOfDay(for: reviewNow.addingTimeInterval(Double(day - 29) * 86_400))
        let wave = 0.55 + 0.45 * sin(Double(day) * 0.7)
        var out = [DailyTokensChart.Point(id: "c\(day)", day: date, agent: .claude, tokens: Int(22_000_000 * wave) + day * 400_000, cost: 180 * wave + 12)]
        if day % 3 != 1 { out.append(DailyTokensChart.Point(id: "x\(day)", day: date, agent: .codex, tokens: Int(14_000_000 * (1.1 - wave)) + 2_000_000, cost: 95 * (1.1 - wave) + 8)) }
        if day % 9 == 4 { out.append(DailyTokensChart.Point(id: "g\(day)", day: date, agent: .antigravity, tokens: 900_000, cost: 1.2)) }
        return out
    }

    model.findings = [
        DoctorFinding(id: "broken-server", severity: .high, category: .performance, agent: .codex,
                      title: "MCP server command not found: project-tools",
                      detail: "The configured launcher is missing from the login PATH. Review the path, or disable this server until you need it.",
                      evidence: ["command: project-tools", "PATH: /opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"], paths: [],
                      fixes: [FixAction(label: "Disable server", kind: .codexMCPEnabled(name: "project-tools", enabled: false))], reclaimBytes: nil),
        DoctorFinding(id: "security-fixture", severity: .high, category: .security, agent: .claude,
                      title: "A skill contains patterns worth a review",
                      detail: "Inspect the matched lines before deciding whether to keep this skill enabled.",
                      evidence: ["curl … | sh in scripts/install.sh:12"], paths: [], fixes: [], reclaimBytes: nil),
        DoctorFinding(id: "claude-md", severity: .medium, category: .context, agent: .claude,
                      title: "CLAUDE.md is oversized",
                      detail: "627 lines load at the start of every session in atlas-web, about 9.1K tokens. Anthropic suggests keeping it concise; move reference material into files that load on demand.",
                      evidence: ["627 lines · ≈9.1K tokens"], paths: [], fixes: [], reclaimBytes: nil),
        DoctorFinding(id: "quota-fixture", severity: .medium, category: .performance, agent: .claude,
                      title: "Claude 7-day window is 72 % used",
                      detail: "A cached reading from the agent. Check the provider for a current allowance.",
                      evidence: [], paths: [], fixes: [], reclaimBytes: nil, limitation: .vendorQuota),
        DoctorFinding(id: "log-db", severity: .low, category: .disk, agent: .codex,
                      title: "Codex log database is 653 MB",
                      detail: "logs_2.sqlite grows with every session. It is safe to move to the Trash while Codex is not running.",
                      evidence: [], paths: [], fixes: [], reclaimBytes: 653_000_000),
        DoctorFinding(id: "stale-trust", severity: .info, category: .hygiene, agent: .claude,
                      title: "4 trusted folders no longer exist",
                      detail: "~/.claude.json still lists projects whose folders were removed.",
                      evidence: [], paths: [], fixes: [], reclaimBytes: nil),
    ]
    return model
}

private func designWindow(_ agent: AgentKind, label: String, used: Double, resetIn: TimeInterval, length: TimeInterval,
                          active: Bool = false, plan: String? = nil, scope: String? = nil) -> QuotaWindow {
    var w = QuotaWindow(agent: agent, label: label, usedPercent: used, resetsAt: reviewNow.addingTimeInterval(resetIn),
                        windowSeconds: length, fetchedAt: reviewNow.addingTimeInterval(-240), plan: plan,
                        source: "~/fixture/quota-cache", note: nil, key: label, isActive: active)
    w.scopeLabel = scope
    return w
}

private func breakdown(_ path: String, api: Double, tool: Double, wall: Double = 0, hookMs: Double = 0, hookCount: Int = 0,
                       apiKeyPresent: Bool = true) -> LatencyBreakdown {
    LatencyBreakdown(projectPath: path, sessionId: "s", when: nil, apiMs: api, apiWithoutRetriesMs: api, toolMs: tool, wallMs: wall,
                     hookMs: hookMs, hookCount: hookCount, mcpColdStartMs: 0, mcpServersMeasured: 0, mcpServersUnmeasured: 0,
                     apiDurationRecorded: apiKeyPresent)
}

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct DesignReviewTests {
    @Test func theOverviewOnAWorkingDay() throws {
        let model = designModel()
        for scheme in [ColorScheme.light, .dark] {
            try render(OverviewView().environmentObject(model).groupBoxStyle(HerdwayCardStyle()).background(HerdwayTheme.canvas)
                        .preferredColorScheme(scheme),
                       size: NSSize(width: 1180, height: 2300), name: "design-overview-\(scheme)")
        }
        try render(OverviewView().environmentObject(model).groupBoxStyle(HerdwayCardStyle()).background(HerdwayTheme.canvas),
                   size: NSSize(width: 860, height: 1100), name: "design-overview-narrow")
    }

    @Test func theOverviewWhenSessionEvidenceIsUnavailable() throws {
        let model = designModel()
        var coverage = SessionCoverage()
        coverage.sourceReadIncomplete = true
        coverage.note = "One Claude Code transcript could not be read. Cached records may be stale."
        model.sessions.coverage[.claude] = coverage
        try render(OverviewView().environmentObject(model).background(HerdwayTheme.canvas)
                    .preferredColorScheme(.dark),
                   size: NSSize(width: 860, height: 1100), name: "design-overview-source-warning")
    }

    @Test func theOverviewBeforeAReadableSessionExists() throws {
        let model = AppModel()
        model.lastRefresh = reviewNow
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.inventory.agents = [AgentStatus(kind: .cursor, homeExists: true, cliPath: nil, version: nil,
                                              homePath: "/fixture/.cursor", dataSizeBytes: 400_000,
                                              lastActivity: nil)]
        for scheme in [ColorScheme.light, .dark] {
            try render(OverviewView().environmentObject(model).background(HerdwayTheme.canvas)
                        .preferredColorScheme(scheme),
                       size: NSSize(width: 860, height: 1100), name: "design-overview-empty-\(scheme)")
        }
    }

    @Test func overviewLinksSwitchPagesInAnOpenWindow() async throws {
        let model = designModel()
        let (window, host) = RightClick.host(
            OverviewView(workspaceDetailsInitiallyOpen: true).environmentObject(model)
                .background(HerdwayTheme.canvas),
            size: NSSize(width: 808, height: 680)
        )
        defer { window.close() }
        for (anchor, title, name) in [
            (OverviewVerdict.quotaCardAnchor, "Quota windows", "quotas"),
            (OverviewView.usageAnchor, "Usage by agent", "usage"),
            (OverviewVerdict.verdictAnchor, "Live sessions", "now")
        ] {
            model.navigate(to: .overview, anchor: anchor)
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(20))
                host.layoutSubtreeIfNeeded()
                if model.overviewAnchorRequest == nil && AXTree.contains(title, in: host) { break }
            }
            #expect(model.overviewAnchorRequest == nil)
            #expect(AXTree.contains(title, in: host), "Missing \(title) after navigating to \(anchor)")
            try write(window, name: "design-link-\(name)")
        }
    }

    @Test func settingsAndSuiteFitTheSettingsWindow() throws {
        let model = designModel()
        for tab in [SettingsTab.general, .suite] {
            model.settingsTab = tab
            try render(SettingsView().environmentObject(model),
                       size: NSSize(width: 640, height: 580), name: "design-settings-\(tab.rawValue)")
        }
    }

    @Test func theDoctorOnAWorkingDay() throws {
        let model = designModel()
        for scheme in [ColorScheme.light, .dark] {
            try render(DoctorView().environmentObject(model).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                       size: NSSize(width: 1180, height: 1300), name: "design-doctor-\(scheme)")
        }
    }

    @Test func theMenuBarPanelOnAWorkingDay() throws {
        let model = designModel()
        for scheme in [ColorScheme.light, .dark] {
            let root = MenuBarDashboard(now: reviewNow, openSection: { _ in }, openQuota: {}, rescan: {}, showingCacheInfo: .constant(false))
                .environmentObject(model).preferredColorScheme(scheme)
            let host = NSHostingView(rootView: root)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 392, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
            #expect(host.fittingSize.width == 392)
            #expect(host.fittingSize.height <= 640)
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            try write(window, name: "design-menu-\(scheme)")
        }
    }

    @Test func theSmallPiecesRender() throws {
        let model = designModel()
        let reading = QuotaReading(window: model.quota.windows[0], now: reviewNow)
        let pieces = VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                RunwayRow(reading: reading)
                RunwayRow(reading: QuotaReading(window: model.quota.windows[1], now: reviewNow))
                RunwayRow(reading: QuotaReading(window: model.quota.windows[3], now: reviewNow))
            }.frame(width: 360)
            HStack(spacing: 18) {
                IconTile(symbol: "stethoscope", tint: .critical, size: 42)
                IconTile(symbol: "gauge.with.dots.needle.67percent", tint: .violet, size: 42)
                IconTile(symbol: AgentKind.cursor.symbol, tint: AgentKind.cursor.tileTint, size: 42)
            }
            HStack(spacing: 10) { ForEach(AgentKind.allCases) { AgentBadge(agent: $0) } }
            AgentStack(agents: AgentKind.allCases, size: 22)
            PageHeader(title: "Your next steps", subtitle: "2 need you · 1 when you have time", symbol: "stethoscope", tint: .critical)
            SectionHeading(title: "Quota windows", subtitle: "Remaining capacity · cached by your agents", symbol: "gauge.with.dots.needle.67percent", tint: .violet)
            MeterBar(value: 0.62, tint: .info)
            HStack(spacing: 16) {
                SuiteBadge(project: .quotaPier, suffix: "RUNWAY")
                SuiteBadge(project: .memoPier, suffix: "PROJECT MEMORY")
                SuiteBadge(project: .mcpTare, suffix: "CALIBRATION")
            }
            HStack(spacing: 12) {
                SchemaTareBar(tokens: 1_200)
                SchemaTareBar(tokens: 6_400)
                SchemaTareBar(tokens: 18_200)
            }
            WorkspacePulseCard(alwaysShow: true).frame(width: 220)
        }
        .padding(24).frame(width: 760, alignment: .leading).background(HerdwayTheme.canvas)
        for scheme in [ColorScheme.light, .dark] {
            try render(pieces.environmentObject(model).preferredColorScheme(scheme), size: NSSize(width: 760, height: 520), name: "design-pieces-\(scheme)")
        }
    }

    /// The greeting is the time of day and, when the account has one, a first name — never a login.
    @Test func theGreetingSaysOnlyWhatItKnows() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let at = { (hour: Int) in calendar.date(from: DateComponents(year: 2026, month: 9, day: 24, hour: hour))! }
        #expect(OverviewGreeting.salutation(at: at(8), calendar: calendar) == "Good morning")
        #expect(OverviewGreeting.salutation(at: at(14), calendar: calendar) == "Good afternoon")
        #expect(OverviewGreeting.salutation(at: at(21), calendar: calendar) == "Good evening")
        #expect(OverviewGreeting.salutation(at: at(2), calendar: calendar) == "Good evening")
        #expect(OverviewGreeting.firstName(from: "Alex Rivera") == "Alex")
        #expect(OverviewGreeting.firstName(from: "jdoe") == nil)
        #expect(OverviewGreeting.firstName(from: "") == nil)
        #expect(OverviewGreeting.firstName(from: "admin") == nil)
        #expect(OverviewGreeting.title(at: at(8), fullName: "Alex Rivera", calendar: calendar) == "Good morning, Alex")
        #expect(OverviewGreeting.title(at: at(8), fullName: "jdoe", calendar: calendar) == "Good morning")
    }

    /// Each clause is a count that has landed; one that has not is left out, never written as zero.
    @Test func theStatusLineLeavesOutWhatHasNotLanded() {
        #expect(OverviewGreeting.status(agentsInUse: 2, liveSessions: 3, needYou: 4) == "2 agents in use · 3 sessions live · 4 things need you")
        #expect(OverviewGreeting.status(agentsInUse: 1, liveSessions: 0, needYou: 0) == "1 agent in use · nothing running · nothing needs you")
        #expect(OverviewGreeting.status(agentsInUse: nil, liveSessions: nil, needYou: nil).isEmpty)
        #expect(OverviewGreeting.status(agentsInUse: 0, liveSessions: nil, needYou: 1) == "1 thing needs you")
    }

    @Test func workspacePulseSaysWhatTheBadgesSay() {
        #expect(WorkspacePulseCard.line(scanning: "Indexing sessions…", attention: 3, live: 2) == "Indexing sessions…")
        #expect(WorkspacePulseCard.line(scanning: "", attention: nil, live: nil) == "Reading your agents' records…")
        #expect(WorkspacePulseCard.line(scanning: nil, attention: 3, live: 2) == "3 things need you.")
        #expect(WorkspacePulseCard.line(scanning: nil, attention: 0, live: 2) == "Watching 2 live sessions.")
        #expect(WorkspacePulseCard.line(scanning: nil, attention: nil, live: nil) == "All quiet. Workspace ready.")
    }

    @Test func allBrandColorsetsAndSuiteMarksExist() {
        for colorName in ["AccentColor", "AccentText", "BrandSignal", "SurfaceHover",
                          "WorkspaceCanvas", "WorkspaceSurface", "WorkspaceInset", "WorkspaceBorder",
                          "TonePositive", "ToneInfo", "ToneCaution", "ToneCritical", "ToneViolet"] {
            #expect(NSColor(named: colorName) != nil, "\(colorName) missing from Assets.xcassets")
        }
        #expect(NSImage(named: "HerdwayMark") != nil)
        #expect(NSImage(named: "HerdwayRange") != nil)
        for project in HerdwayProject.allCases where project != .herdway {
            #expect(NSImage(systemSymbolName: project.symbol, accessibilityDescription: nil) != nil, "\(project.symbol) missing")
        }
        for artwork in HerdwayArtwork.allCases {
            #expect(NSImage(named: artwork.asset) != nil, "\(artwork.asset) missing")
        }
        #expect(SchemaTareBar.tier(for: 1_200) == .lean)
        #expect(SchemaTareBar.tier(for: 5_000) == .moderate)
        #expect(SchemaTareBar.tier(for: 14_200) == .heavy)
    }

    /// The even-pace line is the window's own time left: none once the reset has passed or without a length.
    @Test func theEvenPaceComesFromTheVendorsOwnClock() {
        let now = reviewNow
        #expect(QuotaRunway.timeLeft(resetsAt: now.addingTimeInterval(3_600), windowSeconds: 18_000, now: now) == 0.2)
        #expect(QuotaRunway.timeLeft(resetsAt: now.addingTimeInterval(-60), windowSeconds: 18_000, now: now) == nil)
        #expect(QuotaRunway.timeLeft(resetsAt: now.addingTimeInterval(3_600), windowSeconds: nil, now: now) == nil)
        #expect(QuotaRunway.timeLeft(resetsAt: now.addingTimeInterval(90_000), windowSeconds: 18_000, now: now) == 1)
    }

    private func render<V: View>(_ root: V, size: NSSize, name: String) throws {
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
        #expect(host.frame.width.isFinite && host.frame.height.isFinite)
        #expect(abs(host.frame.width - size.width) < 1, "\(name) did not fit its width")
        try write(window, name: name)
    }

    private func write(_ window: NSWindow, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] else { return }
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try #require(Snapshotter.capture(window)).write(to: folder.appending(path: name + ".png"))
    }
}
