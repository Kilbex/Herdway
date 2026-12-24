import SwiftUI
import MemoPierKit
import Combine
import AppKit
import UniformTypeIdentifiers
import OSLog

enum RefreshReason: String, Sendable { case launch, manual, fileChange, timer, permissionGranted }

/// Bookkeeping still reaches inventory and usage readers, with one fixed deadline instead of a
/// trailing debounce that a busy agent could postpone forever. All other refreshes bypass this rule.
struct ClaudeStateRefreshPolicy {
    static let interval: TimeInterval = 5 * 60
    private(set) var lastScanAt: Date?
    private(set) var fingerprint: String?

    mutating func didScan(fingerprint: String?, at date: Date) {
        self.fingerprint = fingerprint
        lastScanAt = date
    }

    func deadline(reason: RefreshReason, onlyBookkeepingFiles: Bool, containsClaudeStateFile: Bool = true,
                  fingerprint: String?, now: Date) -> Date? {
        guard reason == .fileChange, onlyBookkeepingFiles, let lastScanAt else { return nil }
        if containsClaudeStateFile {
            guard let fingerprint, fingerprint == self.fingerprint else { return nil }
        }
        let due = lastScanAt.addingTimeInterval(Self.interval)
        return due > now ? due : nil
    }

    func shouldSkipSessionPass(reason: RefreshReason, onlyBookkeepingFiles: Bool,
                               containsClaudeStateFile: Bool = true, fingerprint: String?) -> Bool {
        guard reason == .fileChange, onlyBookkeepingFiles, lastScanAt != nil else { return false }
        if containsClaudeStateFile {
            return fingerprint != nil && fingerprint == self.fingerprint
        }
        return true
    }
}

/// The steps of a refresh, in the order they run.
///
/// They were always separate — `refreshAll` has assigned each result as it arrived since the first version —
/// but nothing on screen said so, and every one of them was awaited from the main actor, so a window that was
/// technically up could not draw between them. Both halves of that are the point of naming the phases: each one
/// reports its own state, and the work behind it runs off the main actor.
enum ScanPhase: String, CaseIterable, Sendable, Identifiable, Codable {
    // The order is the order they run, and it changed in round 5. `quota` was seventh: it costs 0.11 s, it is
    // the number the last four rounds put first, and it sat behind six phases so it appeared at about the
    // eighth second of every launch. It reads two local caches and needs nothing but the session list, which
    // is loaded from disk before the scan starts, so it goes first. `settings` is new and holds what the old
    // quota phase carried besides the windows — latency, hook metrics, switches, the skill budget — all of
    // which need the forecast, so they stay behind it.
    //
    // `git` (HANDOFF_PLAN T99) sits after `usage`, once the index has named the sessions and their files, and before
    // the Doctor, which reads its answer. It asks about checkouts, not sessions, and keeps an answer under five
    // minutes old, so a rescan set off by a file change usually asks nothing.
    case quota, permissions, sessions, inventory, disk, usage, git, forecast, settings, runtime, doctor

    var id: String { rawValue }
    var label: String {
        switch self {
        case .permissions: HerdwayL10n.string("Folder access")
        case .inventory: HerdwayL10n.string("Agent folders")
        case .sessions: HerdwayL10n.string("Sessions")
        case .disk: HerdwayL10n.string("Disk")
        case .usage: HerdwayL10n.string("Usage")
        case .git: HerdwayL10n.string("Changed files in git")
        case .forecast: HerdwayL10n.string("Context forecast")
        case .quota: HerdwayL10n.string("Quota")
        case .settings: HerdwayL10n.string("Switches and latency")
        case .runtime: HerdwayL10n.string("Running processes")
        case .doctor: HerdwayL10n.string("Doctor")
        }
    }
}

struct PhaseProgress: Sendable, Hashable {
    enum State: Sendable, Hashable {
        case pending, running
        case done(TimeInterval)
        case skipped(String)

        var isDone: Bool { if case .done = self { return true } else { return false } }
        var isRunning: Bool { self == .running }
    }
    var state: State = .pending
    var detail: String = ""
}

/// Root observable state. All scanning happens off the main actor; results are published here.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var shortcutIssue: String?
    func setLiveShortcut(_ enabled: Bool) {
        let registered = LiveShortcut.shared.configure(enabled: enabled) { [weak self] in
            guard let self, !privacyMode else { return }
            if let first = runtime.liveSessions.orderedByState.waitingForYou.first(where: { $0.hostApp != nil }) { _ = jump(to: first) }
        }
        preferences.globalLiveShortcut = enabled && registered
        shortcutIssue = registered ? nil : HerdwayL10n.string("macOS could not register this shortcut. Check for another app using it.")
    }
    @Published var privacyMode = false {
        didSet {
            guard privacyMode else { return }
            continuationProposal &+= 1
            pendingContinuation = nil
        }
    }
    private var statusPublishedAt = Date.distantPast
    private let viewState = WorkspaceViewState()
    private let quotaState = QuotaState()
    let quotaAttribution = QuotaAttributionCache()
    let capabilityViewData = CapabilityViewData()
    @Published var inventory = Inventory() { didSet { inventoryRevision &+= 1 } }
    private(set) var inventoryRevision: UInt64 = 0
    let projectConfiguration = PreparedViewData<ProjectConfiguration.Key, ProjectConfiguration>()
    let sessionList = PreparedViewData<SessionListPresentation.Key, SessionListPresentation>()
    let sessionState = SessionState()
    var capabilityContext: CapabilityContext {
        get { viewState.capabilityContext }
        set { viewState.capabilityContext = newValue }
    }
    var capabilityBrowser: CapabilityBrowserState {
        get { viewState.capabilityBrowser }
        set { viewState.capabilityBrowser = newValue }
    }
    @Published var capabilityChangeReceipt: CapabilityChangeReceipt?
    private var capabilityRefreshWaiters: [CheckedContinuation<Void, Never>] = []
    private var refreshLoopIsRunning = false
    var sessions: SessionIndex {
        get { sessionState.snapshot.index }
        set { sessionState.snapshot.index = newValue }
    }
    private(set) var noProjectConversationCount: Int {
        get { sessionState.snapshot.presentation.noProject }
        set { sessionState.snapshot.presentation.noProject = newValue }
    }
    private(set) var unknownProjectConversationCount: Int {
        get { sessionState.snapshot.presentation.unknownProject }
        set { sessionState.snapshot.presentation.unknownProject = newValue }
    }
    /// Detail progress has its own publisher so a large read does not redraw the whole workspace.
    let sessionDetails = SessionDetailController()
    var sessionIndexRevision: UInt64 {
        get { sessionState.snapshot.revision }
        set { sessionState.snapshot.revision = newValue }
    }
    private var sessionPresentationGeneration: UInt64 = 0
    /// Session timelines already built, in memory and on disk, so one opened before reopens without its transcript
    /// being read again — after leaving Sessions, and after a relaunch. Not `@Published`: it gains an entry on
    /// every selection, and the pane that asked redraws itself. See `TimelineStore`.
    let timelines = TimelineStore()
    @Published var findings: [DoctorFinding] = []
    // Frequent process samples have their own publisher, so unrelated screens stay idle.
    // While no window or menu-bar popover is visible, keep the authoritative snapshot updated
    // internally without pushing 2-second redraws into hidden SwiftUI views.
    let runtimeUpdates = CurrentValueSubject<RuntimeSnapshot, Never>(RuntimeSnapshot())
    private var latestRuntime = RuntimeSnapshot()
    private(set) var mainWindowVisible = true
    private(set) var menuPopoverVisible = false
    private(set) var overviewVisible = false
    var hasVisibleUISurface: Bool { mainWindowVisible || menuPopoverVisible }
    var isAntigravityQuotaSurfaceVisible: Bool { menuPopoverVisible || (mainWindowVisible && overviewVisible) }
    var runtime: RuntimeSnapshot {
        get { latestRuntime }
        set {
            latestRuntime = newValue
            if hasVisibleUISurface { runtimeUpdates.send(newValue) }
        }
    }

    func setMainWindowVisible(_ visible: Bool) {
        let wasVisible = hasVisibleUISurface
        mainWindowVisible = visible
        handleSurfaceVisibilityChange(wasVisible: wasVisible)
        cancelSurfaceDeferredAntigravityQuotaCheckIfHidden()
        if !wasVisible, visible, overviewVisible {
            scheduleEventAntigravityQuotaCheck(trigger: .surfaceOpened)
        }
    }

    func setOverviewVisible(_ visible: Bool) {
        overviewVisible = visible
        cancelSurfaceDeferredAntigravityQuotaCheckIfHidden()
        if visible, mainWindowVisible {
            scheduleEventAntigravityQuotaCheck(trigger: .surfaceOpened)
        }
    }

    func setMenuPopoverVisible(_ visible: Bool) {
        let wasVisible = hasVisibleUISurface
        menuPopoverVisible = visible
        handleSurfaceVisibilityChange(wasVisible: wasVisible)
        cancelSurfaceDeferredAntigravityQuotaCheckIfHidden()
        if visible { scheduleEventAntigravityQuotaCheck(trigger: .surfaceOpened) }
    }

    /// Triggers an event-driven Antigravity quota check once inventory exposes `agy` while a quota
    /// surface is already visible (covering launch, where Overview appears before the first scan lands).
    func refreshAntigravityQuotaIfSurfaceVisible(
        now: Date = Date(),
        read: (@Sendable (String) async throws -> [QuotaWindow])? = nil
    ) {
        guard isAntigravityQuotaSurfaceVisible else { return }
        scheduleEventAntigravityQuotaCheck(trigger: .surfaceOpened, now: now, read: read)
    }

    private func cancelSurfaceDeferredAntigravityQuotaCheckIfHidden() {
        guard !isAntigravityQuotaSurfaceVisible, deferredAntigravityQuotaTrigger == .surfaceOpened else { return }
        deferredAntigravityQuotaTask?.cancel()
        deferredAntigravityQuotaTask = nil
        deferredAntigravityQuotaTrigger = nil
    }

    private func handleSurfaceVisibilityChange(wasVisible: Bool) {
        guard !wasVisible, hasVisibleUISurface else { return }
        runtimeUpdates.send(latestRuntime)
        let now = Date()
        if Self.quotaClockIsDue(now: now, shown: quotaDisplayDate) {
            quotaDisplayDate = now
            lastQuotaClockCheck = now
            refreshMenuQuota(at: now)
        }
        if !isRefreshing, !HerdwayApp.isHostingTests, !Snapshotter.isScripted,
           let sampledAt = latestRuntime.sampledAt,
           now.timeIntervalSince(sampledAt) >= preferences.runtimeSampleInterval {
            Task { [weak self] in await self?.sampleRuntime() }
        }
    }
    @Published var forecasts: [String: ContextForecast] = [:]   // key: "\(agent)|\(projectPath)"
    @Published var benchResults: [String: MCPBenchResult] = [:]  // key: MCPServerRecord.id
    @Published var usage = UsageSignals()
    @Published var disk = DiskReport()
    var quota: QuotaSnapshot {
        get { quotaState.snapshot }
        set { quotaState.snapshot = newValue }
    }
    /// Where each of those windows has been, from the samples the agents have already written.
    ///
    /// Codex needed no waiting period — it stamps a `rate_limits` block on every turn, and this Mac had
    /// 19,637 of them in the eight days on disk when this shipped — so the sparkline on a Codex card is
    /// history, not a chart that starts today. Claude keeps one snapshot and overwrites it, so its series
    /// begins at the first fetch Herdway saw and the card says so.
    private(set) var quotaHistory: QuotaHistorySnapshot {
        get { quotaState.history }
        set { quotaState.history = newValue }
    }
    /// When this Mac's indexed sessions of each agent were running, so a quota card can tell a rise this Mac's
    /// agent did not make (`QuotaJump`). Rebuilt with the index, never on a quota poll.
    private(set) var localActivity: LocalActivity {
        get { sessionState.snapshot.presentation.localActivity }
        set { sessionState.snapshot.presentation.localActivity = newValue }
    }
    /// Menu-bar titles must be plain native labels. Advance their clock from the existing runtime sampler
    /// instead of embedding a TimelineView in NSStatusBarButton's label (which can re-enter image layout).
    var quotaDisplayDate: Date {
        get { quotaState.displayDate }
        set { quotaState.displayDate = newValue }
    }
    /// The menu-bar status item's title, symbol and tooltip, built once per reading rather than sorted inside
    /// the status item's own view body. See `refreshMenuQuota()`.
    private(set) var menuQuota: MenuQuota {
        get { quotaState.menu }
        set { quotaState.menu = newValue }
    }
    /// What macOS has said about notifications from Herdway, for Settings and the report. Read at launch and
    /// after every request; never assumed.
    @Published private(set) var noticeAuthorization: NoticeAuthorization = .unknown
    @Published private(set) var codeSignature: CodeIdentity.Signature?
    /// The login item as macOS reports it, read when Settings opens and after every change.
    @Published var loginItemState: LoginItem.State = .off
    /// Why the last login-item change failed, for the caption under the toggle.
    @Published var loginItemMessage: String?
    @Published var availability = HerdwayAvailability(defaults: Preferences.store)
    private var systemActivityObserver: AnyCancellable?
    private var checkingAvailability = false
    var noticesAreBlocked: Bool {
        HerdwayAvailability.noticesBlocked(noticeAuthorization, quota: preferences.notifyQuota,
            waiting: preferences.notifyLiveWaiting, finished: preferences.notifyLiveFinished)
    }
    func availabilityReport(days: Int, now: Date = Date()) -> [String: MemoryJSON] {
        HerdwayAvailability.counts(defaults: availability.defaults, since: now.addingTimeInterval(-Double(days) * 86400),
                                 until: now, permission: noticeAuthorization)
    }
    /// Where quota notices go. The system center in the app; a test installs a recorder.
    var noticeDelivery: any NoticeDelivery = SystemNoticeDelivery.shared
    /// Where Reveal in Finder and Copy Path go: Finder and the general pasteboard; a test installs a recorder.
    var finder: any FinderBridge = SystemFinder()
    var sessionTerminal: any SessionTerminalBridge = SystemSessionTerminal()
    let resumeLocations = ResumeLocations()
    let updateSchedule: UpdateSchedule
    var resumingSessionIDs: Set<String> {
        get { viewState.resumingSessionIDs }
        set { viewState.resumingSessionIDs = newValue }
    }
    var noticeStore = QuotaNoticeStore.shared
    /// What has been said already; see `QuotaNotifier`.
    private(set) var noticeLedger = QuotaNoticeLedger()
    private var isNotifyingQuota = false
    private var pendingQuotaNotice: QuotaSnapshot?
    private var quotaPollTask: Task<Void, Never>?
    private(set) var workNoteRefreshTask: Task<Void, Never>?
    private var workNoteRefreshToken = UUID()
    private var pendingWorkNoteSources: [String: SessionIndexer.WorkNoteSource] = [:]
    private var unindexedWorkNoteSources: [String: SessionIndexer.WorkNoteSource] = [:]
    private var recentWorkNotesPending = false
    private var quotaRevision: UInt64 = 0
    private var localQuotaRevision: UInt64 = 0
    /// The poll's read is injectable so ordering against a refresh can be tested without real stores.
    var quotaPollReader: @Sendable (SessionIndex, QuotaReader.CodexCache) async -> QuotaSnapshot = { sessions, cache in
        await Task.detached(priority: .utility) {
            QuotaReader.read(claude: ClaudeConfig(), sessions: sessions, codexCache: cache)
        }.value
    }
    /// Every fix Herdway has applied, newest first, with the backup each one wrote.
    @Published private(set) var fixRecords: [FixRecord] = [] {
        didSet { outcomesGeneration &+= 1 }
    }
    /// What each of those fixes did to the number it was for, re-measured by the last scan.
    @Published private(set) var outcomes: [FixOutcome] = []
    /// Why this launch's scan has nothing cached to show first, or nil when it had a cache. The Overview draws
    /// the scan as a checklist while a cold one runs, and says why a new build's first scan takes longer.
    enum ColdStart: Sendable { case fresh, newBuild }
    @Published private(set) var coldStart: ColdStart?
    func setColdStartForTesting(_ start: ColdStart?) { coldStart = start }
    /// Reads the ledger the way launch does, without the rest of launch (the login shell, the stores).
    func loadLedgerForTesting() async { fixRecords = await ledger.load() }
    /// Findings the person has marked reviewed, by id. See `FindingReviews`.
    @Published private(set) var reviews: [String: FindingReview] = [:]
    /// Counts the moments "Next up" emptied because of something the person did — a review, an applied fix —
    /// so the Doctor can mark each one once, and never for a scan that merely found less.
    @Published private(set) var tidyMoments = 0
    /// The moments a change's next session started lighter than its project's sessions usually differ (T75), by
    /// change, so the card that shows it can mark it once — the same pattern as `tidyMoments`. Per change rather
    /// than one counter: a celebration fires whenever its trigger changes, so a shared count would have sparked
    /// every visible card each time any one of them was confirmed.
    @Published private(set) var confirmationMoments: [String: Int] = [:]
    /// Changes whose next session had already been found when the last outcome pass ran. Nil until the first pass
    /// of this process, which only learns them.
    private var knownConfirmations: Set<String>?
    /// When the person last reviewed or applied something, until a diagnosis that reflects it has been judged.
    private var personActedAt: Date?
    /// The window's undo stack, so Edit ▸ Undo and ⌘Z take back the last change Herdway made. The main window
    /// sets it; a change made while no window is open is still undoable from its card and from Backups.
    weak var undoManager: UndoManager?
    /// One target per registered change, so taking a change back from its card can remove it from the stack.
    private var undoTokens: [String: UndoToken] = [:]
    /// Which Settings tab is showing, so the Doctor's footer can open the backups list directly.
    var generalPane: GeneralPane {
        get { viewState.generalPane }
        set { viewState.generalPane = newValue }
    }
    var settingsTab: SettingsTab {
        get { viewState.settingsTab }
        set { viewState.settingsTab = newValue }
    }
    @Published var latency: [String: LatencyBreakdown] = [:]   // key: projectPath (Claude Code only records this)
    /// Claude Code's own hook percentiles per project, read once per scan rather than in the Hooks view's body.
    @Published var hookMetrics: [ProjectHookMetrics] = []
    /// `skillListingBudgetFraction` from ~/.claude/settings.json, so the Skills header does not reparse the
    /// state file on every render to print one percentage.
    @Published var claudeSkillBudgetFraction: Double = 0.01
    /// `skillListingMaxDescChars`, the length Claude Code cuts a description at; the Doctor and the Skills
    /// table colour the same number.
    @Published var claudeSkillMaxDescChars: Int = 1536
    /// Every switch Herdway can name a number for, with what the file says beside what the records show. Built
    /// during the scan because it reads the config files and the login environment, neither of which belongs
    /// in a view's body.
    @Published var switches: [SwitchRecord] = []
    /// What each agent's store holds, what each can contribute to the requested window, and the window they
    /// share. Stored rather than computed for the same reason as `switches`: five view bodies read it — two
    /// on the Overview, the chart, the Sessions header, every Agents tile — and as a computed property each
    /// read walked all 3,593 records again on every render. Storing it also fixes "now" for a scan, so the
    /// tile, the chart's rule and the Sessions header cannot disagree about where the window starts.
    var historyCoverage: HistoryCoverage {
        get { sessionState.snapshot.presentation.history }
        set { sessionState.snapshot.presentation.history = newValue }
    }
    /// The cross-agent totals over that common window. The Overview's two headline tiles read from here.
    var comparableTotals: ComparableTotals {
        get { sessionState.snapshot.presentation.totals }
        set { sessionState.snapshot.presentation.totals = newValue }
    }
    /// The three sentences at the top of the Overview (T21). Stored rather than computed for the same reason
    /// as `historyCoverage`: it walks the session index for the quota window's largest spender, and the
    /// runtime sampler re-renders the Overview every two seconds.
    var verdict: OverviewVerdict {
        get { viewState.verdict }
        set { viewState.verdict = newValue }
    }
    /// The measured agent named by both the startup tile and the token conclusion.
    var overviewStartup: OverviewStartup? {
        get { viewState.overviewStartup }
        set { viewState.overviewStartup = newValue }
    }
    /// What the last `rebuildVerdict()` cost. T21's acceptance is that the strip is on screen with the rest of
    /// the scan's results, so the number is reported in the launch log beside the phases rather than assumed.
    private(set) var verdictBuildSeconds: TimeInterval {
        get { viewState.verdictBuildSeconds }
        set { viewState.verdictBuildSeconds = newValue }
    }
    /// Per-agent record counts and totals. Stored for the same reason as `historyCoverage`: the Overview's
    /// agent strip and the Agents section asked for them as `sessions(for:)`, `topLevelSessions(for:)` and
    /// `childRunCount(for:)` — four filters over all 3,364 records, each building an array of whole records,
    /// inside a `.help(…)` string that SwiftUI rebuilds on every render of the card.
    private(set) var agentTallies: [AgentKind: AgentSessionTally] {
        get { sessionState.snapshot.presentation.tallies }
        set { sessionState.snapshot.presentation.tallies = newValue }
    }
    func tally(for agent: AgentKind) -> AgentSessionTally { agentTallies[agent] ?? AgentSessionTally() }
    /// One bar per agent per day for the Overview chart. Stored for the same reason as `historyCoverage`: as
    /// a computed property it walked all 3,593 records and called `Calendar.startOfDay` on each of them, and
    /// the chart card reads it twice — once to test for emptiness, once to draw — so every render of the
    /// Overview paid for it twice, and the runtime sampler re-renders that view every two seconds.
    var dailyPoints: [DailyTokensChart.Point] {
        get { sessionState.snapshot.presentation.daily }
        set { sessionState.snapshot.presentation.daily = newValue }
    }
    /// Thirteen weeks of days for the Sessions header and the Overview's Your week, with the week's facts (T77).
    /// Stored for the same reason as `dailyPoints`: it walks the index and formats a sentence per day, which a view
    /// body must not do on every render. Built with the index, and again when the local day turns.
    var activity: ActivityCalendar {
        get { sessionState.snapshot.presentation.activity }
        set { sessionState.snapshot.presentation.activity = newValue }
    }
    /// What the agents recorded about how their sessions went, across sessions (RECORD_PLAN T89–T92): limit events, the
    /// week's endings, each project's prompts and commands, the sessions that ran with prompts bypassed.
    var recordedFacts: RecordedFacts {
        get { sessionState.snapshot.presentation.facts }
        set { sessionState.snapshot.presentation.facts = newValue }
    }
    /// What git said, the last time it was asked, about the files the sessions changed (HANDOFF_PLAN T99). In memory
    /// only — git's state is now, and a cache on disk would make it then — so a launch starts with none.
    @Published var git = GitSnapshot()
    /// The sessions with a changed file still uncommitted, each project's changed files, and the Doctor's card: the
    /// records and `git` together, rebuilt when either changes.
    var editFacts: EditFacts {
        get { sessionState.snapshot.presentation.edits }
        set { sessionState.snapshot.presentation.edits = newValue }
    }
    /// The `git` to run, resolved once per launch; `.some(nil)` when none can be run without macOS offering to
    /// install the Command Line Tools.
    var gitTool: String?? = nil
    var gitToolResolver: @Sendable () async -> String? = { await GitTool.resolve() }
    var gitRunnerFactory: (@Sendable (String) -> GitRunner)? = nil
    /// The git pass under way, which the next one waits for (`afterEarlierGitPass`).
    var gitQueue: Task<Void, Never>?
    var editFactsGeneration: UInt64 = 0
    /// Sessions whose checkouts are being asked again from the inspector, so a second press waits for the first.
    var gitChecksInFlight: Set<String> {
        get { viewState.gitChecksInFlight }
        set { viewState.gitChecksInFlight = newValue }
    }
    var isBenching: Bool {
        get { viewState.isBenching }
        set { viewState.isBenching = newValue }
    }

    /// A section another view asked to open, consumed by `ContentView` and cleared. The selection itself stays
    /// in the window's scene storage, so it is still restored on relaunch; this is only the request to move,
    /// which the Overview's cards and conclusions use to reach their supporting detail.
    var sectionRequest: SidebarSection? {
        get { viewState.sectionRequest }
        set { viewState.sectionRequest = newValue }
    }
    /// Which tab inside a container section to open, consumed alongside `sectionRequest`.
    var inventoryTabRequest: InventoryTab? {
        get { viewState.inventoryTabRequest }
        set { viewState.inventoryTabRequest = newValue }
    }
    var agentsTabRequest: AgentsTab? {
        get { viewState.agentsTabRequest }
        set { viewState.agentsTabRequest = newValue }
    }
    var overviewAnchorRequest: String? {
        get { viewState.overviewAnchorRequest }
        set { viewState.overviewAnchorRequest = newValue }
    }

    /// Kept until a window consumes it, so menu-bar links work when the main window was closed.
    func navigate(to section: SidebarSection, anchor: String? = nil) {
        overviewAnchorRequest = section == .overview ? anchor : nil
        inventoryTabRequest = nil
        agentsTabRequest = nil
        sectionRequest = section
    }

    /// The same, for a destination that names a tab: "open Skills" is now Inventory ▸ Skills.
    func navigate(to destination: NavDestination) {
        overviewAnchorRequest = nil
        inventoryTabRequest = destination.inventoryTab
        agentsTabRequest = destination.agentsTab
        sectionRequest = destination.section
    }
    var showQuickNavigation: Bool {
        get { viewState.showQuickNavigation }
        set { viewState.showQuickNavigation = newValue }
    }
    var agentRequest: AgentKind? {
        get { viewState.agentRequest }
        set { viewState.agentRequest = newValue }
    }
    /// Things the ⌘K palette asked a section to open, consumed and cleared by the section that shows them — the
    /// same shape as `agentRequest`, one level further in than `sectionRequest`.
    var projectPage: ProjectDetail.Page {
        get { viewState.projectPage }
        set { viewState.projectPage = newValue }
    }

    func openProjectMemory() {
        projectPage = .memory
        navigate(to: .projects)
    }

    var projectRequest: String? {
        get { viewState.projectRequest }
        set { viewState.projectRequest = newValue }
    }
    /// Sessions remembers its list and selection while the app runs, just as Inventory does.
    var sessionRelationships: SessionRelationships {
        get { sessionState.snapshot.presentation.relationships }
        set { sessionState.snapshot.presentation.relationships = newValue }
    }
    var sessionQuery: SessionQuery {
        get { viewState.sessionQuery }
        set { viewState.sessionQuery = newValue }
    }
    var sessionSelection: SessionRecord.ID? {
        get { viewState.sessionSelection }
        set { viewState.sessionSelection = newValue }
    }
    /// A route also ends an explicit transcript search when its query happens to be unchanged.
    private(set) var sessionNavigationRevision: UInt64 {
        get { viewState.sessionNavigationRevision }
        set { viewState.sessionNavigationRevision = newValue }
    }
    var skillRequest: SkillRecord.ID? {
        get { viewState.skillRequest }
        set { viewState.skillRequest = newValue }
    }
    var serverRequest: MCPServerRecord.ID? {
        get { viewState.serverRequest }
        set { viewState.serverRequest = newValue }
    }
    /// The same request for the three record kinds ⌘K does not list but a Projects context row links to (T78):
    /// consumed by Sub-Agents and by Rules & Commands as Skills and MCP Servers consume theirs. Written on a click
    /// only, so they add no renders while nothing is being opened.
    var subagentRequest: SubAgentRecord.ID? {
        get { viewState.subagentRequest }
        set { viewState.subagentRequest = newValue }
    }
    var instructionRequest: InstructionFileRecord.ID? {
        get { viewState.instructionRequest }
        set { viewState.instructionRequest = newValue }
    }
    var commandRequest: CommandRecord.ID? {
        get { viewState.commandRequest }
        set { viewState.commandRequest = newValue }
    }

    var isRefreshing: Bool {
        get { viewState.isRefreshing }
        set { viewState.isRefreshing = newValue }
    }
    private(set) var isPreparingScan: Bool {
        get { viewState.isPreparingScan }
        set { viewState.isPreparingScan = newValue }
    }
    var isScanBusy: Bool { isPreparingScan || isRefreshing }
    let scanActivity = ScanActivity()
    var refreshStatus: String {
        get { scanActivity.status }
        set { scanActivity.status = newValue }
    }
    @Published var lastRefresh: Date?
    @Published var lastError: String?
    var actionNotice: String? {
        get { viewState.actionNotice }
        set { viewState.actionNotice = newValue }
    }
    /// Changes on every assignment to `actionNotice`, including one that repeats the words already there. The toast's dwell timer is
    /// keyed on it: keyed on the text, "Copied /a/b" posted twice in five seconds kept the first notice's timer and vanished early.
    var noticeSerial: Int { viewState.noticeSerial }
    /// The ledger record the current `actionNotice` is about, when that notice reports a change Herdway wrote a
    /// backup for. The notification offers Undo for it, so a switch flipped in Inventory — where no Doctor card
    /// shows the outcome — can be taken back from the same place that said it happened.
    var noticeRecordID: String? {
        get { viewState.noticeRecordID }
        set { viewState.noticeRecordID = newValue }
    }
    let preferences: Preferences

    /// Per-phase state of the current (or last) refresh, so the window can show what has landed and what has
    /// not instead of one spinner that means "something is happening".
    var phases: [ScanPhase: PhaseProgress] {
        get { scanActivity.phases }
        set { scanActivity.phases = newValue }
    }
    /// Which phases have produced a result at least once in this process.
    ///
    /// Separate from `phases`, which `beginPhases()` resets to `.pending` at the start of *every* scan — so a
    /// rescan would otherwise make every screen claim to be scanning again — and separate because `phases` is
    /// rewritten hundreds of times per scan by the session indexer's progress callback, and a view that reads
    /// it re-renders on each one. This set only grows, and only nine times.
    private(set) var completedPhases: Set<ScanPhase> {
        get { viewState.completedPhases }
        set { viewState.completedPhases = newValue }
    }
    /// The one runtime fact every screen other than Live Runtime shows, published as its own value.
    ///
    /// `runtime` is replaced by every sample, and the observation system tracks the property, not the bytes: the
    /// Overview reads a single count out of it and was therefore re-laid-out — chart, tiles, tables and all —
    /// thirty times a minute because some process's CPU percentage had moved by a tenth. This changes only
    /// when the count does, which on a quiet machine is never.
    private(set) var liveSessionCount: Int {
        get { viewState.liveSessionCount }
        set { viewState.liveSessionCount = newValue }
    }
    /// The short names of the live sessions that have stopped for the person (`LiveSession.callsForYou`), in the
    /// order they are listed. Published on its own for the reason `liveSessionCount` is: the sidebar, the sidebar pulse, the
    /// greeting and the menu bar icon read this and must not redraw on every two-second sample — it changes only
    /// when a session starts or stops waiting.
    private(set) var waitingForYou: [String] {
        get { viewState.waitingForYou }
        set { viewState.waitingForYou = newValue }
    }
    /// This copy has been opened before and this build has a What's New list it has not shown (`WhatsNew`, T84).
    /// Decided once at launch — a first launch that answers the welcome is marked as having seen it — and cleared
    /// when the list is opened.
    @Published private(set) var whatsNewDue = false
    /// What has been seen of each live session's turns, so a notice is said once (`LiveNotifier`). In memory only.
    private(set) var liveWatch = LiveWatch()
    /// Finds the app above a live session's process, and brings one forward. The real ones ask the kernel and
    /// AppKit (`SessionHost`); a test installs its own, since a fixture's pids are not this Mac's.
    var hostResolver: @MainActor (Int32) -> LiveHostApp? = { SessionHost.resolve($0) }
    var hostActivator: @MainActor (LiveHostApp) -> Bool = { SessionHost.activate($0) }
    /// The pid of the app in front, which decides whether a session's person is already looking at it.
    var frontmostApp: @MainActor () -> Int32? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    /// Hosts already looked up, by pid: the walk up the process tree is a handful of system calls per session and
    /// the answer cannot change while the process lives. Pruned to the pids of the last sample.
    private var hostCache: [Int32: LiveHostApp?] = [:]
    /// What macOS has said about each protected folder Herdway reads. Populated before the first scan.
    @Published var folderAccess: [ProtectedFolder: FolderAccessState] = [:]
    /// The sentence to show while a consent dialog may be on screen, or nil.
    @Published var folderAccessMessage: String?
    /// What the whole refresh's file reads cost — every phase, not just the inventory scan. Shown in
    /// Settings ▸ Diagnostics. `inventory.io` is the inventory scan's own slice of the same record.
    @Published var scanIO = ScanIOReport()

    /// A refresh asked for while one was running. Dropping it left a fix's result off the screen until the
    /// next unrelated scan: the fixed finding stayed listed, and pressing it again reported an error.
    private(set) var pendingRefresh: RefreshReason? {
        get { viewState.pendingRefresh }
        set { viewState.pendingRefresh = newValue }
    }
    /// True only when a queued `.fileChange` came exclusively from bookkeeping files with an unchanged
    /// Claude inventory fingerprint; any non-bookkeeping or explicit refresh clears it.
    private var pendingSkipSessionPass = false
    private var lastQuotaClockCheck = Date.distantPast
    private(set) var antigravityQuotaPolicy = AntigravityQuotaPolicy()
    private var eventAntigravityQuotaTask: Task<Void, Never>?
    private var deferredAntigravityQuotaTask: Task<Void, Never>?
    private var deferredAntigravityQuotaTrigger: AntigravityQuotaTrigger?
    var hasDeferredAntigravityQuotaCheck: Bool { deferredAntigravityQuotaTask != nil }
    /// A scan ended since the automatic bench last looked for servers that are due — kept apart from `pendingRefresh`,
    /// which a deliberate request replaces: a `claude mcp add` whose file-change pass was coalesced into a ⌘R never got
    /// benched. Every scan but the launch's, which benches once the samplers are running (`launch`): Settings says
    /// "after each scan", and only file changes used to count, so with automatic rescans off no ⌘R benched a new server.
    /// Also left set by a check turned away by a bench already running, which makes the check when it ends.
    private var autoBenchDue = false
    /// Counts scans, so a bench recompute can tell that one started while it worked (`recomputeAfterBench`).
    private(set) var scanGeneration = 0
    /// Bench results changed while a scan was running or overtook a recompute: recompute once the scans end.
    private var benchChangedDuringScan = false
    private var bootstrapped = false
    private var runtimeTask: Task<Void, Never>?
    private let codexQuotaCache = QuotaReader.CodexCache()
    private var samplingRuntime = false
    private let scanner = InventoryScanner()
    let sessionIndexer: SessionIndexer
    private let doctor = DoctorEngine()
    private let processMonitor = ProcessMonitor()
    private let benchStore = BenchStore()
    /// The actual check, separated so queue changes can be exercised without starting local servers.
    var benchRunner: @MainActor (MCPServerRecord, TimeInterval, MCPCheckApproval?) async -> MCPBenchResult = { server, timeout, approval in
        await MCPBench.run(server, timeout: timeout, approval: approval)
    }
    /// Which fix wrote which backup. Nothing else in the app could answer that, so a backup folder full of
    /// timestamped file names was the only undo Herdway offered.
    private let ledger: FixLedger
    private let reviewStore: FindingReviewStore
    private let diskAudit = DiskAudit()
    let projectMemoryClient = ProjectMemoryClient()
    @Published var memoryRevision = 0
    @Published var pendingContinuation: ContinueRequest?
    var continuationProposal: UInt64 = 0
    let continueLocations = ContinueLocations()
    private(set) var memoryLabels = MemoryLabels()
    var notFollowedUp: [SessionRecord] {
        sessionState.snapshot.presentation.notFollowedUp
    }
    private var followupGeneration = 0
    private var followupUpdatedAt = Date.distantPast
    @Published var memoryScopes: [String: SessionMemoryScope] = [:]
    private var watcher: DirectoryWatcher?
    private var claudeStateRefresh = ClaudeStateRefreshPolicy()
    private static let scanLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Herdway", category: "Scan")
    private var claudeStateRefreshTask: Task<Void, Never>?
    private var deferredClaudeChange: DirectoryWatcher.Change?
    private var fileChangeTriggerNames: Set<String> = []
    private var preferencesChanges: AnyCancellable?
    private var lifecycleObservers = Set<AnyCancellable>()
    private var writerManager: ProjectManager?
    private var systemStopRequestedAt: Date?
    private var ownsNoteWriter = false
    @Published private(set) var notesEnabledForQuit = false
    var keepOnMenuQuit: Bool { preferences.keepOnQuit == true && hasBackgroundWork && !showWelcome }
    private var hasBackgroundWork: Bool {
        notesEnabledForQuit || preferences.notifyQuota || preferences.notifyLiveWaiting || preferences.notifyLiveFinished
    }
    /// Installed by a scene's openSettings environment action on macOS 14+. Kept when the main window closes.
    var settingsOpener: (@MainActor () -> Void)?

    /// `ledger` is a parameter only so a test that applies and undoes fixes can keep its records out of the ledger
    /// file other suites assert about (see `FixLedger.file`); `preferences` so one that answers the welcome keeps
    /// the answer out of the user's own settings; `reviews` for the same reason as the ledger. `updateChecker`
    /// lets an outage fixture hold the real scheduler's request without network access. The app passes none.
    init(ledger: FixLedger = FixLedger(), preferences: Preferences = Preferences(), reviews: FindingReviewStore = FindingReviewStore(),
         sessionIndexer: SessionIndexer = SessionIndexer(), updateChecker: UpdateChecker = UpdateChecker()) {
        self.ledger = ledger
        self.preferences = preferences
        self.updateSchedule = UpdateSchedule(preferences: preferences, checker: updateChecker)
        self.reviewStore = reviews
        self.sessionIndexer = sessionIndexer
        if !HerdwayApp.isHostingTests, !Snapshotter.isScripted {
            startWriter(ProjectManager())
        }
        // Apply persisted language preference across Herdway and its sibling packages.
        HerdwayLocalization.apply(selection: preferences.appLanguageSelection, persistAppleLanguages: false)
        // EnvironmentObject does not observe nested objects. Forward preferences so every scene stays current.
        preferencesChanges = preferences.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
    }

    /// Concrete display language currently active in Herdway.
    var activeLanguage: HerdwayLanguage {
        preferences.appLanguageSelection.concreteLanguage ?? HerdwayLocalization.current
    }

    /// Locale injected into every SwiftUI scene for live language switching.
    var activeLocale: Locale { activeLanguage.locale }

    /// Applies a new in-app language choice across Herdway and all three sibling packages,
    /// then refreshes cached display labels such as the menu-bar quota string.
    func applyLanguageSelection(_ selection: AppLanguageSelection) {
        preferences.appLanguageSelection = selection
        HerdwayLocalization.apply(selection: selection)
        refreshMenuQuota()
        objectWillChange.send()
    }

    deinit {
        runtimeTask?.cancel()
        quotaPollTask?.cancel()
        workNoteRefreshTask?.cancel()
        claudeStateRefreshTask?.cancel()
        eventAntigravityQuotaTask?.cancel()
        deferredAntigravityQuotaTask?.cancel()
    }

    // MARK: Lifecycle

    func bootstrap() async {
        // `.task` on the window's content runs again whenever the window is re-created (the app stays alive
        // in the menu bar); the second run rescanned everything and installed a second watcher.
        guard !bootstrapped else { return }
        bootstrapped = true
        isPreparingScan = true
        // In a task of its own, which the window's does not cancel. SwiftUI cancels a `.task` when its window
        // closes, and a person can close this one mid-launch while the app lives on in the menu bar: the launch
        // went on inside a cancelled task and reached the automatic bench that way. `MCPStdioClient.request`
        // races each reply against a `Task.sleep`, which a cancelled task ends at once — so a healthy server was
        // saved as failing with `CancellationError()` and, a failed result being re-benched only after a day,
        // listed as failing until the next one. Everything here is the app's lifecycle, not the window's.
        await Task { await self.launch() }.value
    }

    private func launch() async {
        // The login shell, resolved in the background from the first moment — unless this launch opens on the
        // welcome, in which case nothing of the person's runs until they have read what Herdway is about to do.
        //
        // It costs 1.97 s on this Mac and nothing before the inventory's version probes needs it, but every
        // call site that did need it used to pay for it in full, in whichever phase happened to ask first —
        // which after round 5 reordered the phases was the quota read, the one number this plan puts first.
        // Started here, it overlaps the cache load, the permission probe and the quota read, and is ready
        // before the phase that runs someone else's process.
        //
        // The hold is the whole of Q20's fix. `$SHELL -l -i` runs the person's own rc files, and an rc file
        // that reads from `~/Documents` or `cd`s into a Desktop project makes macOS raise a folder dialog —
        // before the welcome that exists to explain those dialogs is even on screen. See `LoginEnvironment.hold`.
        if needsWelcome { LoginEnvironment.shared.hold() }
        LoginEnvironment.shared.warm()
        let signingIdentity = Task.detached(priority: .userInitiated) { CodeIdentity.current }
        benchResults = await benchStore.load()
        fixRecords = await ledger.load()
        reviews = await reviewStore.load()
        noticeLedger = await noticeStore.load()
        codeSignature = await signingIdentity.value
        SystemNoticeDelivery.shared.onOpen = { [weak self] in self?.openFromNotice() }
        SystemNoticeDelivery.shared.onOpenLive = { [weak self] session in self?.openFromLiveNotice(session) }
        decideWhatsNew()
        // Read at launch as well as when Settings opens: the Diagnostic Report states it, and a report opened before
        // Settings ever was said "login item off" on a Mac that opens Herdway at login.
        await refreshSystemStates()
        // This remains active with the main window closed, unlike a view's scene-phase callback.
        systemActivityObserver = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in Task { @MainActor [weak self] in await self?.refreshSystemStates() } }
        // Read before the first scan for the same reason the session cache is: the quota card is the first
        // card on the page, and its sparkline is on disk already.
        quotaHistory = await QuotaHistory.shared.load()
        let checked = await Task.detached(priority: .utility) { AntigravityQuota.lastCheck() }.value
        antigravityQuotaPolicy.seed(lastCheckedAt: checked.first?.fetchedAt)
        if !checked.isEmpty, antigravityCheck == .idle, !quota.windows.contains(where: { $0.agent == .antigravity }) {
            quota.windows += checked
            quotaDisplayDate = Date()
            lastQuotaClockCheck = quotaDisplayDate
            refreshMenuQuota()
        }
        // The session index Herdway wrote last time, before any scanning starts.
        //
        // Every number on the first screen except the quota is a function of this file — the Sessions badge,
        // the two totals, the daily chart, the coverage strip — and it was read in the third phase, after an
        // inventory scan, so for about four seconds of every launch the window showed dashes over a 6.7 MB
        // cache that was already on disk. It is published here with the time it was written, and the index
        // phase replaces it a few seconds later with whatever has changed since.
        let cached = await sessionIndexer.loadCache()
        // A scan that starts from nothing is the one worth watching step by step (`ScanChecklist`).
        coldStart = cached != nil ? nil : await sessionIndexer.lastCacheRefusal == .otherBuild ? .newBuild : .fresh
        if let cached {
            await publishSessionIndex(cached)
            // What the tiles, the badge and the daily chart can draw from this cache, not only how many
            // records it holds: "3,409 records" is not evidence that the chart has bars, and the chart is
            // half of what the acceptance is about.
            // The footprint is appended to each of the three launch milestones, not reported once at the end,
            // because "the app uses N MB" is a question about which stage asked for it: on this Mac the
            // process is 60 MB before this line and the cache decode is the single largest step in a launch.
            Snapshotter.note(String(format: "cache-ready %.3f  %d records  %d chart days  indexed %@  footprint=%.1f MB", Date().timeIntervalSince(Snapshotter.launchedAt),
                                    cached.sessions.count, dailyPoints.count,
                                    (cached.indexedAt.map { Format.relative($0) } ?? "at an unknown time") as NSString,
                                    Double(Memory.physicalFootprint()) / 1e6))
        } else {
            // Said out loud. An absent line is indistinguishable from a machine that has never been scanned,
            // and a check script that treats "no line" as "no cache" would pass on a build where the cache
            // silently stopped loading.
            Snapshotter.note(String(format: "cache-ready none %.3f  no decodable session cache on disk", Date().timeIntervalSince(Snapshotter.launchedAt)))
        }
        // Ask for the protected folders before anything reads one, so a consent dialog reads as a dialog and
        // not as a hang. `probe` returns as soon as every folder has answered, or after a short settle — a
        // folder still waiting is skipped by the scan and rescanned by `watchFolderAccess` when it answers.
        // The scan starts that watcher itself, at the moment it skips a folder; see `watchFolderAccess`.
        //
        // The agents' folders are watched from before the launch scan, not after it: a setting or skill written
        // during the scan — 20 s on this Mac after a new build — was read by no pass and noticed only when
        // something else changed. A change that lands mid-scan is kept by `refreshAll` for one more pass. The
        // watched folders are the agents' own homes, never Desktop, Documents or Downloads, so this asks macOS for
        // nothing, and transcripts and rollouts are filtered out (`DirectoryWatcher.isRelevant`).
        await installWatcher()
        isPreparingScan = false
        await refreshAll(reason: .launch)
        startRuntimeSampling()
        startQuotaPolling()
        await autoBenchIfNeeded()
    }

    /// True while a `watchFolderAccess` task is waiting on an answer, so a rescan cannot start a second one.
    private var watchingFolderAccess = false
    /// The probe the scan asks. The shared one in the app, whose answers `GuardedIO` consults; a test passes a
    /// fresh one so that no real folder is opened and no dialog is raised.
    var folderProbe: FolderAccessProbe = .shared

    /// Clears the waiting line the moment macOS answers for a folder the scan had to skip, and rescans it.
    ///
    /// Started by the scan when it skips a folder, not by `bootstrap` once the launch scan has finished. The
    /// launch scan takes 20 s on this Mac and a person answers the dialog in two or three, so a watcher that
    /// started afterwards found nothing outstanding and returned: the sidebar went on saying "Waiting for macOS
    /// to grant access…" over an answer given long before, and the files the scan had skipped under Desktop,
    /// Documents and Downloads were not read until the next rescan. Seen on 2026-09-19: the three dialogs were
    /// answered 2–4 s after launch, and the ready file's `permissions` line still read `skipped` at `ready`.
    ///
    /// The rescan goes through `refreshAll`, which queues `.permissionGranted` behind a scan still running.
    private func watchFolderAccess(skipped: Set<ProtectedFolder>) {
        guard !watchingFolderAccess, !skipped.isEmpty else { return }
        watchingFolderAccess = true
        let probe = folderProbe
        Task { [weak self] in
            await probe.awaitAnswers(for: skipped)
            guard let self else { return }
            self.watchingFolderAccess = false
            self.folderAccess = probe.snapshot()
            self.folderAccessMessage = probe.waitingMessage
            await self.refreshAll(reason: .permissionGranted)
        }
    }

    /// Publishes what the probe knows and, while a folder's answer is still outstanding, starts the watcher that
    /// clears the line and rescans once it arrives. Returns the waiting sentence, or nil when nothing is waiting.
    @discardableResult
    func publishFolderAccess() -> String? {
        let snapshot = folderProbe.snapshot()
        let waiting = Set(snapshot.filter { $0.value.isWaiting }.keys)
        folderAccess = snapshot
        folderAccessMessage = FolderAccessProbe.waitingMessage(for: waiting)
        watchFolderAccess(skipped: waiting)
        return folderAccessMessage
    }

    // MARK: First launch

    /// The welcome sheet is up.
    ///
    /// Herdway had no first launch. A person who opened the DMG saw a scan start, up to three macOS dialogs asking
    /// for Desktop, Documents and Downloads with nothing on screen saying why, and — once the scan ended — every
    /// MCP server in their configuration started, one after another, by an app they had opened a minute earlier.
    /// `Preferences.firstLaunchDone` had existed since v1 and nothing read it.
    @Published var showWelcome = false
    /// The protected folders the first scan is about to ask macOS for, so the welcome can name them first.
    @Published private(set) var welcomeFolders: Set<ProtectedFolder> = []
    /// The agents whose folders exist on this Mac, found with one `stat` each before anything is scanned.
    @Published private(set) var welcomeAgents: [AgentKind] = []
    /// Resumed when the welcome is dismissed; the launch scan is parked on it just before the folder probe.
    private var welcomeGate: CheckedContinuation<Void, Never>?
    /// Once per process, so a rescan cannot put the sheet up a second time, and neither can `-herdway.welcome`.
    private var welcomeShown = false

    /// Whether this launch opens on the welcome: the first interactive launch, or a scripted one that asks for it
    /// with `-herdway.welcome YES` so it can be photographed. Any other scripted run is measuring a launch, and a
    /// sheet waiting for a click would hold its scan until the script gave up.
    var needsWelcome: Bool {
        guard !welcomeShown else { return false }
        if Snapshotter.forcesWelcome { return true }
        return !preferences.firstLaunchDone && !Snapshotter.isScripted
    }

    /// The welcome, then the probe that raises macOS's folder dialogs — in that order, which is the point of both.
    /// The first launch says what is about to be asked before macOS asks it; this is the one place the scan waits
    /// for the welcome, and it waits for nothing else.
    ///
    /// Returns how long the welcome held it, which is not part of what the phase cost.
    @discardableResult
    func askForFolders(_ needed: Set<ProtectedFolder>, agents: [AgentKind]) async -> TimeInterval {
        let started = Date()
        await awaitWelcome(folders: needed, agents: agents)
        let waited = Date().timeIntervalSince(started)
        guard !quitting else { return waited }
        await folderProbe.probe(needed: needed)
        return waited
    }

    /// Puts the welcome up and waits for it to be dismissed, or returns at once when this launch has none.
    func awaitWelcome(folders: Set<ProtectedFolder>, agents: [AgentKind]) async {
        guard needsWelcome else { return }
        welcomeShown = true
        welcomeFolders = folders
        welcomeAgents = agents
        refreshStatus = "Waiting for the welcome to be read…"
        showWelcome = true
        await withCheckedContinuation { welcomeGate = $0 }
    }

    /// Records the answer and lets the launch scan go on to the folder probe. Also what the sheet calls when it
    /// was reopened from the Help menu, where there is no scan waiting and only the answer is recorded.
    func finishWelcome(autoBench: Bool) {
        preferences.autoBenchStdio = autoBench
        // Someone meeting Herdway for the first time has no earlier build to compare this one with: the welcome is
        // their introduction, and the What's New list is marked read rather than offered a minute later.
        if !preferences.firstLaunchDone { preferences.whatsNewSeen = WhatsNew.edition }
        preferences.firstLaunchDone = true
        showWelcome = false
        releaseLoginEnvironment()
        welcomeGate?.resume()
        welcomeGate = nil
    }

    /// Lets the login shell run again after the welcome, and re-reads the quota if it turns out to point
    /// somewhere else than the process environment did.
    ///
    /// The quota is the one number read *before* the welcome (round 5 put it first, at 0.11 s, so the card at
    /// the top of the page is not waiting behind six phases). While the shell is held it is read against
    /// `CLAUDE_CONFIG_DIR` and `CODEX_HOME` as the GUI process has them — which is the right answer on every
    /// Mac that does not set them in an rc file, and the wrong one on a Mac that does. Rather than hold the
    /// quota too, it is read again when, and only when, those three variables actually differ.
    private func releaseLoginEnvironment() {
        guard LoginEnvironment.shared.isHeld else { return }
        let before = LoginEnvironment.shared.release().overrides
        Task { [weak self] in
            // Off the main actor: resolving the shell is the 1.97 s this whole hold is about.
            let after = await Task.detached(priority: .userInitiated) { LoginEnvironment.shared.locations.overrides }.value
            guard let self, before != after else { return }
            // The watcher went in while the shell was held, on the folders the app's own environment names. A
            // `CODEX_HOME` or `CLAUDE_CONFIG_DIR` set only in a shell file moves an agent's folder, and without this
            // nothing written in the one it really reads rescanned for the rest of that first session.
            if self.watcher != nil { await self.installWatcher() }
            let sessions = self.sessions
            let fresh = await Task.detached(priority: .userInitiated) { QuotaReader.read(claude: ClaudeConfig(), sessions: sessions) }.value
            await self.applyQuota(fresh)
        }
    }

    /// The sheet went away without its button — the window closed under it. The scan goes on, since holding it
    /// would leave an empty window with nothing to say why; nothing is recorded, so the welcome comes back on the
    /// next launch, and until it has been answered no server is started on Herdway's own initiative.
    func welcomeClosedWithoutAnswer() {
        showWelcome = false
        // The sheet is gone either way, so the reason to hold the shell is gone with it: the scan goes on, and
        // holding past this point would leave the rest of the launch on a PATH with no Homebrew and no nvm in
        // it, which reports every agent as uninstalled. Nothing is recorded, so the welcome comes back.
        // A quit skips it: `quit()` stops the scan before the folder probe, and a shell spawned on the way out
        // is a dialog raised as the app goes away.
        if !quitting { releaseLoginEnvironment() }
        welcomeGate?.resume()
        welcomeGate = nil
    }

    /// Set by `quit()`: the scan parked on the welcome goes no further than the welcome.
    private(set) var quitting = false
    /// What `quit()` finally calls. A property only so a test can see that it was called without ending the test
    /// host; the app never replaces it.
    var terminate: @MainActor () -> Void = { NSApp.terminate(nil) }

    func startWriter(_ manager: ProjectManager) {
        guard writerManager == nil else { return }
        writerManager = manager
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let owns = (try? manager.noteWriterStarted(writer: "Herdway", version: version)) == true
        ownsNoteWriter = owns
        Task { await WorkNoteRunner.shared.setLeaseActive(owns) }
        notesEnabledForQuit = (try? manager.workNotesEnabled()) == true
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.willPowerOffNotification).sink { [weak self] _ in
            self?.systemStopRequestedAt = Date()
        }.store(in: &lifecycleObservers)
        workspace.publisher(for: NSWorkspace.didWakeNotification).sink { [weak self] _ in
            self?.writerHeartbeat(force: true)
        }.store(in: &lifecycleObservers)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification).sink { [weak self] _ in
            self?.recordOrderlyExit()
        }.store(in: &lifecycleObservers)
    }

    func writerHeartbeat(now: Date = Date(), force: Bool = false) {
        if availability.heartbeat(now: now, force: force) {
            let owns = (try? writerManager?.noteWriterAlive(now: now.timeIntervalSince1970)) == true
            ownsNoteWriter = owns
            Task { await WorkNoteRunner.shared.setLeaseActive(owns) }
        }
    }

    func recordOrderlyExit() {
        let system = systemStopRequestedAt.map { Date().timeIntervalSince($0) < 120 } ?? false
        let cause = availability.recordExit(ownerQuit: quitting, system: system)
        try? writerManager?.noteWriterStopped(reason: cause.writerReason)
        if !HerdwayApp.isHostingTests {
            sessionIndexer.flushPendingCacheSynchronously()
        }
    }

    func menuQuit(chooseKeep: @MainActor () -> Bool = AppModel.askToKeepRunning,
                  closeWindows: @MainActor () -> Void = AppModel.closeAppWindows) {
        if let writerManager { notesEnabledForQuit = (try? writerManager.workNotesEnabled()) == true }
        guard !showWelcome, hasBackgroundWork else { quit(); return }
        if preferences.keepOnQuit == nil { preferences.keepOnQuit = chooseKeep() }
        if preferences.keepOnQuit == true { closeWindows() } else { quit() }
    }

    private static func askToKeepRunning() -> Bool {
        let alert = NSAlert()
        alert.messageText = HerdwayL10n.string("Keep Herdway in the menu bar?")
        alert.informativeText = HerdwayL10n.string("Work notes and notices stop when Herdway quits. Closing the window keeps them going.")
        alert.addButton(withTitle: HerdwayL10n.string("Keep in Menu Bar"))
        alert.addButton(withTitle: HerdwayL10n.string("Quit Completely"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func closeAppWindows() {
        for window in NSApp.windows where window.isVisible && window.canBecomeMain {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
    }

    /// ⌘Q, and the welcome's Quit button.
    ///
    /// AppKit does not quit while a sheet is attached to a window: measured on 2026-09-19, `NSApp.terminate` returned
    /// and the process stayed up behind the welcome, so a person who opened Herdway and wanted out at the first
    /// screen could not leave except through Force Quit. The change preview had the same effect. The sheets go
    /// first, then the app. A welcome closed this way is not an answer, and the scan parked on it stops before the
    /// folder probe — resuming it into the probe would put macOS's dialogs up as the app went away.
    func quit() {
        quitting = true
        if showWelcome { welcomeClosedWithoutAnswer() }
        pendingChange = nil
        continuationProposal &+= 1
        pendingContinuation = nil
        // Sheets the model does not own — the Suite showcase, the Doctor's limits sheet — close the same way.
        for window in NSApp.windows { if let sheet = window.attachedSheet { window.endSheet(sheet) } }
        let finish = terminate
        Task { @MainActor in
            // Long enough for a sheet's dismissal to finish; `terminate` refuses while one is still attached. It
            // does not return when it quits, so each pass after the first is a refusal being retried.
            for pause in [350, 500, 500] {
                try? await Task.sleep(for: .milliseconds(pause))
                finish()
            }
            // Still running: AppKit would not quit. A scan that stops at the folder probe is not a state to leave
            // the app in, so it goes back to working and ⌘Q can be pressed again.
            quitting = false
        }
    }

    /// Reopens the welcome from the Help menu, naming the folders the last scan actually asked about.
    ///
    /// Not over a welcome that is already up: on the first launch that one names the folders the scan is about to
    /// ask for, and replacing them with the answers so far — none yet — would tell the person macOS has nothing
    /// to ask just before it asks.
    func reopenWelcome() {
        guard !showWelcome else { return }
        welcomeFolders = Set(folderAccess.compactMap { folder, state -> ProtectedFolder? in
            switch state {
            case .granted, .denied, .waiting: folder
            case .notProbed, .absent, .notNeeded: nil
            }
        })
        welcomeAgents = AgentKind.withFolders
        showWelcome = true
    }

    // MARK: Phases

    private func beginPhases() {
        phases = Dictionary(uniqueKeysWithValues: ScanPhase.allCases.map { ($0, PhaseProgress()) })
    }

    private func phase(_ p: ScanPhase, _ state: PhaseProgress.State, _ detail: String = "") {
        var e = phases[p] ?? PhaseProgress()
        e.state = state
        if !detail.isEmpty { e.detail = detail }
        phases[p] = e
        switch state {
        case .running: refreshStatus = detail.isEmpty ? "\(p.label)…" : detail
        // A phase that was skipped has still answered: macOS refused the folder, so what it would have found
        // is not coming, and a screen that keeps saying "scanning…" about it is the same lie in the other
        // direction.
        case .done, .skipped: completedPhases.insert(p)
        case .pending: break
        }
    }

    /// A callback already queued on main may arrive after the index has finished or a later scan has begun.
    func reportSessionProgress(_ message: String, generation: Int) {
        guard generation == scanGeneration, phases[.sessions]?.state == .running else { return }
        phase(.sessions, .running, message)
    }

    /// Marks a phase landed without running one. Tests only: the rule in `DataState.resolve` is about what
    /// happens across a rescan, and driving a real scan from a test would read the user's home.
    func noteLandedForTesting(_ p: ScanPhase) { completedPhases.insert(p) }

    /// Fills the three derived values a scan would publish, for a render that has to show a populated screen.
    /// Tests only, for the reason `noteLandedForTesting` gives: these are written by the scan and the runtime
    /// sampler, and driving either from a test would read the user's home.
    func applyDesignFixtureForTesting(tallies: [AgentKind: AgentSessionTally], liveSessions: Int, history: QuotaHistorySnapshot) {
        agentTallies = tallies
        liveSessionCount = liveSessions
        quotaHistory = history
    }

    /// Adds the one-line summary to a phase that has already finished, without disturbing its timing.
    private func detail(_ p: ScanPhase, _ text: String) {
        guard var e = phases[p] else { return }
        e.detail = text
        phases[p] = e
    }

    // What the three phases that had no result closure report now. Pure and named, so the rule they exist for
    // — a phase says what it found, never the line it showed while it was working — can be asserted without a
    // scan of the real machine. The other seven phases build their detail at the call site, where it is one
    // expression over values the phase has just produced.

    nonisolated static func usageDetail(projects: Int, skills: Int, servers: Int) -> String {
        "\(Format.count(projects, "project")) · \(Format.count(skills, "skill")) and \(Format.count(servers, "server")) with recorded use"
    }
    nonisolated static func forecastDetail(_ count: Int) -> String {
        "\(count.formatted()) project-and-agent forecast\(count == 1 ? "" : "s")"
    }
    nonisolated static func settingsDetail(switches: Int, timed: Int) -> String {
        "\(Format.count(switches, "switch", "switches")) · \(Format.count(timed, "project")) timed"
    }

    /// Runs one phase off the main actor, timing it and publishing its state around the work — and reporting
    /// what it found.
    ///
    /// Everything here used to run *on* the main actor: re-parsing a 162 KB `~/.claude.json`, walking every
    /// indexed session for the forecast, assembling the project list. The window was up while that happened
    /// and could not draw.
    ///
    /// `result` is not optional, and that is the point. `phase(_:_:_:)` keeps the previous detail when given an
    /// empty one — so a `.done` with no detail left the *progress* line standing as the phase's answer, and
    /// two of the ten phases finished by reporting "Computing usage…" and "Forecasting context…" in the ready
    /// file, in Settings ▸ Diagnostics, and in the diagnostic report a tester sends when a number looks wrong.
    /// Every other phase names what it found; these could not, because this helper had nowhere to put it.
    private func run<T: Sendable>(_ p: ScanPhase, _ detail: String, _ work: @escaping @Sendable () -> T,
                                  result: @Sendable (T) -> String) async -> T {
        phase(p, .running, detail)
        let started = Date()
        let value = await Task.detached(priority: .userInitiated, operation: work).value
        phase(p, .done(Date().timeIntervalSince(started)), result(value))
        return value
    }

    /// The pending rescan for a changed setting, so a stepper pressed five times rescans once.
    private var settingsRescan: Task<Void, Never>?

    /// A setting that changes what the scan reads — the history window, whether temporary folders are projects, the
    /// context window the skill budget is taken from — rescans once the person has stopped changing it. It did not
    /// rescan at all: the Settings caption promised "Increase to see more history", and nothing moved until the next
    /// file change or relaunch, so the change looked ignored.
    func scanSettingChanged() {
        // Opt-out takes effect for an in-flight note without waiting for the debounced scan or runtime heartbeat.
        Task { [weak self] in
            guard let self else { return }
            await WorkNoteRunner.shared.gitSettingChanged(enabled: preferences.checkGitForEdits)
        }
        settingsRescan?.cancel()
        settingsRescan = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_200))
            guard !Task.isCancelled, let self else { return }
            // The scan runs in a task of its own: cancelling this one is for a change made while it waits, and must
            // never reach a scan already under way (the `bootstrap` lesson — a cancelled scan skips its forced runtime
            // sample and leaves the folder probe spinning).
            Task { @MainActor [weak self] in await self?.refreshAll(reason: .manual) }
        }
    }

    func refreshAll(reason: RefreshReason, triggerNames: Set<String> = [], skipSessionPass: Bool = false) async {
        // Launch will read the current settings once its cache is ready. Early button presses must not
        // start another scan alongside cache restoration or queue an identical second launch pass.
        guard !isPreparingScan else { return }
        fileChangeTriggerNames.formUnion(triggerNames)
        if reason != .launch { autoBenchDue = true }
        if isRefreshing {
            // A deliberate request replaces whatever is waiting. A file change is kept as well — one more pass,
            // however many arrive — but never in place of a deliberate one: `.manual` is what forces the disk
            // audit.
            //
            // File changes used to be dropped here, as "usually an agent writing its transcript" that "the
            // watcher delivers the next one after this scan ends anyway". Neither holds. `DirectoryWatcher`
            // ignores transcripts (`isRelevant`), so what arrives is a settings file, a skill folder or
            // `~/.claude.json`; and it delivers one callback per burst and never repeats it (`handle`) — two
            // writes half a second apart gave one callback 3.8 s later and nothing in the ten seconds after. A
            // second `claude mcp add` made while the first one's scan was benching its server stayed off the
            // screen until something else was written.
            // A granted folder is not allowed to stand in for a waiting `.manual` either, or the fix that
            // queued it would find the disk audit it forces skipped.
            if reason == .manual {
                pendingRefresh = .manual
                pendingSkipSessionPass = false
            } else if reason == .permissionGranted, pendingRefresh != .manual {
                pendingRefresh = .permissionGranted
                pendingSkipSessionPass = false
            } else if reason == .fileChange {
                if pendingRefresh == nil {
                    pendingRefresh = .fileChange
                    pendingSkipSessionPass = skipSessionPass
                } else if pendingRefresh == .fileChange && !skipSessionPass {
                    pendingSkipSessionPass = false
                }
            }
            return
        }
        isRefreshing = true
        refreshLoopIsRunning = true
        pauseSessionDetailsForRefresh()
        // `lastError` is left alone: no scan sets it, so clearing it here only erased a failed fix's message —
        // usually before it could be read, since the fix's own write wakes the watcher a few seconds later.
        await runRefresh(reason: reason, skipSessionPass: reason == .fileChange && skipSessionPass)
        isRefreshing = false
        // One more pass for whatever arrived meanwhile, whatever it was: a fix that wrote a file, or a
        // change on disk the watcher saw. Not recursive — a request during that pass is coalesced the same way.
        while let next = pendingRefresh {
            let nextSkip = pendingSkipSessionPass
            pendingRefresh = nil
            pendingSkipSessionPass = false
            isRefreshing = true
            await runRefresh(reason: next, skipSessionPass: next == .fileChange && nextSkip)
            isRefreshing = false
        }
        let verificationWaiters = capabilityRefreshWaiters
        capabilityRefreshWaiters.removeAll()
        refreshLoopIsRunning = false
        for waiter in verificationWaiters { waiter.resume() }
        await refreshLiveFindings()
        startQueuedSessionDetails()
        // After the scans rather than inside the last one, as `launch()` does: a bench can take the server
        // timeout per server, and run from inside the scan it held `isRefreshing` — the spinner, the disabled
        // Refresh button and the paused runtime sampler and quota clock — for all of it.
        // A bench that finished while a scan was running: the scan read the results before they were saved.
        if benchChangedDuringScan {
            benchChangedDuringScan = false
            await recomputeAfterBench()
        }
        // Started rather than awaited. A bench can take the server timeout per due server, and awaited here it held
        // whoever awaited this refresh: `launch`, whose runtime sampler and quota clock started only after it — a
        // request merged into the launch scan made the launch bench every server first — and a fix's "Applying…"
        // sheet (`refreshForCapabilityChange`). A bench already running takes the check when it ends (`bench`).
        if autoBenchDue {
            autoBenchDue = false
            Task { @MainActor [weak self] in await self?.autoBenchIfNeeded() }
        }
    }

    private func runRefresh(reason: RefreshReason, skipSessionPass: Bool = false) async {
        let started = Date()
        scanGeneration &+= 1
        claudeStateRefreshTask?.cancel()
        claudeStateRefreshTask = nil
        deferredClaudeChange = nil
        let triggers = fileChangeTriggerNames.sorted()
        fileChangeTriggerNames.removeAll()
        let stateFingerprint = await Task.detached(priority: .utility) {
            ClaudeConfig.inventoryFingerprint(at: ClaudeConfig.defaultStateFile)
        }.value
        claudeStateRefresh.didScan(fingerprint: stateFingerprint, at: started)
        beginPhases()
        // The read budget and the record of what the reads cost, reset once for the whole refresh rather than
        // by whichever phase happens to run first. The inventory used to reset it, and after round 5 reordered
        // the phases that was the fourth of ten.
        GuardedIO.state.beginScan()
        // One line per scan, so a script can tell "the inventory ran twice" from "the app scanned twice".
        // A launch that is granted a folder part-way through legitimately rescans, and the ready file's own
        // `phase` block — dumped once at the end from `model.phases`, which `beginPhases()` has just cleared —
        // then describes only the last of them. The check script requires exactly one of these before it
        // believes any per-phase number.
        let triggerSuffix = reason == .fileChange ? " triggers=" + triggers.map {
            $0.replacingOccurrences(of: "\n", with: "?").replacingOccurrences(of: "\r", with: "?")
        }.joined(separator: ",") : ""
        Snapshotter.note(String(format: "scan-start %.3f  %@%@", Date().timeIntervalSince(Snapshotter.launchedAt),
                                reason.rawValue as NSString, triggerSuffix as NSString))
        Self.scanLog.notice("scan-start reason=\(reason.rawValue, privacy: .public)\(triggerSuffix, privacy: .public)")

        // ---- Quota, first ----
        //
        // It reads two local caches — `cachedUsageUtilization` in ~/.claude.json and the `rate_limits` blocks
        // in the newest Codex rollout tails — and costs about a tenth of a second. It used to be the seventh
        // of nine phases, so the card that four rounds of this plan put first said "Reading local quota…" for
        // eight seconds of every launch. Nothing it reads is behind a folder-consent dialog, and the session
        // list it needs to find the newest rollouts is loaded from the cache at bootstrap, so it can run
        // before the permission probe rather than after the whole scan.
        let quotaStarted = Date()
        phase(.quota, .running, "Reading quota windows…")
        let earlySessions = sessions
        let quotaCache = codexQuotaCache
        // With the rollouts written since the last index, as the two-minute poll reads it. Without them this read
        // saw only indexed sessions, so a scan replaced the poll's newer reading — from a Codex session started
        // since — with an older one, and showed that until the index pass had finished and the quota was re-read.
        let early = await Task.detached(priority: .userInitiated) {
            QuotaReader.read(claude: ClaudeConfig(), sessions: earlySessions, codexCache: quotaCache)
        }.value
        await applyQuota(early)
        phase(.quota, .done(Date().timeIntervalSince(quotaStarted)), quotaDetail(early))
        Snapshotter.note(String(format: "quota-ready %.3f  %d window(s)", Date().timeIntervalSince(Snapshotter.launchedAt), early.windows.count))
        // Which rollouts that reading came from, so the pass after the index knows whether to repeat it.
        let earlyCandidates = QuotaReader.codexCandidates(earlySessions)

        // ---- Folder access, before anything reads a protected folder ----
        //
        // Only the guarded folders something Herdway reads actually lives under are asked for. The agents name
        // their own project roots in files that are not themselves guarded — `~/.claude.json`, Codex's
        // `config.toml`, Antigravity's project registry, Copilot's trusted folders, OpenCode's database — so the
        // question can be narrowed before it is put rather than asking for all three and hoping. The cached
        // session index, already loaded at bootstrap, adds the roots those files have forgotten.
        let permissionsStarted = Date()
        phase(.permissions, .running, "Checking folder access…")
        // Which identity this copy carries, in the scripted record. A launch that pays for a consent dialog
        // and a launch that does not are otherwise indistinguishable in these numbers, and the difference is
        // this line: macOS stores the answer against the designated requirement, so an ad-hoc build asks
        // again after every rebuild and the launch it asks on is not comparable with the one before it.
        if let signature = codeSignature {
            Snapshotter.note(String(format: "code-identity %.3f  %@%@", Date().timeIntervalSince(Snapshotter.launchedAt),
                                    signature.label as NSString,
                                    (signature.survivesRebuild ? "" : "  (folder answers do not survive a rebuild)") as NSString))
        }
        let (configuredRoots, presentAgents) = await Task.detached(priority: .userInitiated) {
            (Array(ProjectDiscovery.knownProjects(claude: ClaudeConfig(), codex: CodexConfig(), antigravity: AntigravityConfig(),
                                                 copilot: CopilotConfig(), opencode: OpenCodeConfig(), expandCursorWorkspaces: false).keys),
             AgentKind.withFolders)
        }.value
        let needed = FolderAccessProbe.needed(for: configuredRoots + earlySessions.sessions.map(\.projectPath) + capabilityBrowser.additionalProjects)
        // The time a person spent reading the welcome is theirs, not the scan's: left in, the first launch's
        // "Folder access" read 20-odd seconds in Settings ▸ Diagnostics and in the ready file.
        let readingWelcome = await askForFolders(needed, agents: presentAgents)
        // Quit from the welcome: no probe was run, so nothing past this line may read a protected folder.
        if quitting { GuardedIO.state.endScan(); return }
        // A Cursor .code-workspace can point outside the folder that contains the file itself. Resolve
        // those folders only after the welcome and first probe, then probe any newly named protected roots.
        let cursorRoots = await Task.detached(priority: .userInitiated) {
            CursorSessions.projectDirectories().map(\.path)
        }.value
        let additionalFolders = FolderAccessProbe.needed(for: cursorRoots).subtracting(needed)
        if !additionalFolders.isEmpty { await folderProbe.probe(needed: additionalFolders) }
        if let msg = publishFolderAccess() { phase(.permissions, .skipped(msg), msg) }
        else { phase(.permissions, .done(Date().timeIntervalSince(permissionsStarted) - readingWelcome), grantedFoldersSummary()) }

        let force = reason == .manual
        let audit = diskAudit
        async let diskTask = audit.run(force: force)

        // ---- Sessions, before the inventory ----
        //
        // The inventory used to run twice: once before the session index, which had not yet named the
        // projects, and again afterwards for the ones it named. The ready file reported only the second,
        // because the second `phase(.inventory, .done(…))` overwrote the first — which is where round 4's
        // "53 % of the scan outside any phase" went. Indexing first means the scan knows every project before
        // it walks one, so the inventory runs once and the ready file's line is the whole of it.
        let previous = sessions
        let idx: SessionIndex
        if reason == .fileChange && skipSessionPass && !previous.sessions.isEmpty {
            // A 5-minute bookkeeping-only burst (such as `~/.claude.json` usage/metrics updates) does not
            // alter Codex/Claude/Antigravity transcripts. Finished sessions already reach the index via
            // incremental turn-end and 2-minute refreshes; manual Refresh and real config edits still walk all.
            idx = previous
            phase(.sessions, .skipped("Bookkeeping update"), "Skipped on bookkeeping-only update")
        } else {
            phase(.sessions, .running, "Indexing sessions…")
            let sessionsStarted = Date()
            let days = preferences.sessionHistoryDays
            let progressGeneration = scanGeneration
            let statusThrottle = StatusThrottle()
            let pass = await sessionIndexer.pass(previous: previous, historyDays: days, progress: { [weak self] msg in
                // A scripted run gets the sub-steps with timestamps, so a slow index can be attributed to a source
                // without attaching a sampler. Interactive runs print nothing.
                if Snapshotter.readyFile != nil { print(String(format: "[%.3f] %@", Date().timeIntervalSince(Snapshotter.launchedAt), msg as NSString)) }
                // One line per batch of eight transcripts can be dozens a second. Bound main-actor deliveries;
                // ScanActivity confines their invalidation to the views that display progress.
                guard statusThrottle.admits(msg) else { return }
                Task { @MainActor in self?.reportSessionProgress(msg, generation: progressGeneration) }
            })
            idx = pass.index
            await publishSessionIndex(idx, revision: pass.revision)
            phase(.sessions, .done(Date().timeIntervalSince(sessionsStarted)), pass.detail)
            Snapshotter.note(String(format: "sessions-ready %.3f  %d records  footprint=%.1f MB", Date().timeIntervalSince(Snapshotter.launchedAt), idx.sessions.count,
                                    Double(Memory.physicalFootprint()) / 1e6))
        }

        // ---- Inventory, once, with every project the index named ----
        phase(.inventory, .running, "Scanning agent folders…")
        let inventoryStarted = Date()
        let inv = await scanner.scan(extraProjects: Array(Set(idx.sessions.map(\.projectPath) + capabilityBrowser.additionalProjects)), resetsReadBudget: false,
                                     reusingSkillDirectories: reason == .fileChange)
        // Shown early only on the first scan, when there is nothing else to show. The scanner's result has no
        // projects (`ProjectAssembler` fills them below) and no usage counts (`UsageAggregator`); published on a
        // rescan it emptied the Projects list, dropped its sidebar badge and read "0 of N ever invoked" for the
        // whole disk and usage phases. A rescan keeps the last assembled inventory until this one is assembled.
        if lastRefresh == nil {
            inventory = inv
            refreshAntigravityQuotaIfSurfaceVisible()
        }
        phase(.inventory, .done(Date().timeIntervalSince(inventoryStarted)),
              "\(Format.count(inv.skills.count, "skill")) · \(Format.count(inv.mcpServers.count, "server")) · \(Format.count(inv.instructionFiles.count, "instruction file")) · \(Format.count(inv.projectRootsScanned, "project root")) probed")
        Snapshotter.note(String(format: "inventory-run %.3f  %d project roots probed  footprint=%.1f MB", Date().timeIntervalSince(inventoryStarted), inv.projectRootsScanned,
                                Double(Memory.physicalFootprint()) / 1e6))

        // ---- Disk ----
        phase(.disk, .running, "Measuring disk…")
        let diskStarted = Date()
        disk = await diskTask
        phase(.disk, .done(Date().timeIntervalSince(diskStarted)), Format.bytes(disk.entries.reduce(0) { $0 + $1.bytes }))

        // ---- Usage and projects ----
        let includeTemporary = preferences.includeTemporaryProjects
        let scanned = inv
        let assembled = await run(.usage, "Computing usage…") { () -> (UsageSignals, Inventory) in
            let signals = UsageAggregator.aggregate(sessions: idx, inventory: scanned)
            var applied = UsageAggregator.apply(usage: signals, to: scanned)
            applied.projects = ProjectAssembler.assemble(inventory: applied, sessions: idx, includeTemporary: includeTemporary)
            return (signals, applied)
        } result: { Self.usageDetail(projects: $0.1.projects.count, skills: $0.0.skillEvidence.count, servers: $0.0.mcpUsage.count) }
        usage = assembled.0
        inventory = assembled.1
        refreshAntigravityQuotaIfSurfaceVisible()
        await ClaudeFollowRunner.shared.run(client: projectMemoryClient, trigger: reason == .launch ? .launch : reason == .fileChange ? .noteChange : .rescan,
            onChange: { [weak self] in if let self { await self.memoryDidSync() } })
        if let labels = try? await MemoryLabelsStore.shared.load() { memoryLabels = labels }
        availability.indexed(sessions.sessions, labels: memoryLabels, notesOn: notesEnabledForQuit)
        memoryScopes = (try? await projectMemoryClient.sessionScopes(records: sessions.sessions,
            paths: assembled.1.projects.map(\.path), includeRegisteredBindings: true)) ?? memoryScopes
        await refreshPickupSources()
        memoryRevision += 1
        await refreshFollowups()
        if watcher != nil { await installWatcher() }

        if ownsNoteWriter {
            await WorkNoteRunner.shared.run(workNoteInput(),
                client: projectMemoryClient, trigger: reason == .launch ? .launch : .rescan,
                onChange: { [weak self] in if let self { await self.memoryDidSync() } })
        }
        await refreshAvailability()

        // ---- Git: what it says now about the files the sessions changed ----
        phase(.git, .running, ScanCopy.scanning(.git))
        let gitStarted = Date()
        switch await askGit(index: idx, force: force) {
        case .notAsked(let why): phase(.git, .skipped(why), why)
        case .asked(let detail): phase(.git, .done(Date().timeIntervalSince(gitStarted)), detail)
        }
        // What a fix's recheck compares with the time it was applied (`FixVerification`). The findings also
        // read the session index, which this scan read before the walk, so the scan's own start is the time
        // everything it publishes is at least as new as. The walk's end let a fix applied during the scan be
        // "checked" by a scan that read the file before it: "Check complete · issue remains" for a fix that worked.
        inventory.scannedAt = started
        // After the last whole-inventory assignment: applying the sizes earlier would be overwritten by it.
        applyDiskSizes()

        // ---- Forecast ----
        let forInventory = inventory
        let bench = benchResults
        let window = preferences.claudeContextWindow
        let memoryContext = (try? await projectMemoryClient.contextCosts(paths: forInventory.projects.map(\.path), knownScopes: memoryScopes)) ?? [:]
        forecasts = await run(.forecast, "Forecasting context…") {
            ContextForecaster.forecastAll(inventory: forInventory, sessions: idx, bench: bench, claudeWindow: window, projectMemory: memoryContext)
        } result: { Self.forecastDetail($0.count) }

        // ---- Switches, latency, hook metrics (all read ~/.claude.json, and all need the forecast) ----
        let forForecasts = forecasts
        // The quota windows were read in the first phase. They are read again only when the index has changed
        // which Codex rollouts the reader would look at — a launch that re-indexes nothing keeps the reading
        // it already showed, rather than paying for it twice to print the same six numbers.
        let repeatQuota = QuotaReader.codexCandidates(idx) != earlyCandidates
        let derived = await run(.settings, "Reading switches and latency…") {
            Self.claudeDerived(inventory: forInventory, bench: bench, sessions: idx, forecasts: forForecasts, quota: repeatQuota)
        } result: { Self.settingsDetail(switches: $0.switches.count, timed: $0.latency.count) }
        if let fresh = derived.quota {
            await applyQuota(fresh)
            detail(.quota, quotaDetail(fresh) + " · re-read after indexing")
        } else {
            // The reading did not change, but the index walk between the two readings collects the window
            // history, so the sparklines have to be picked up even when the six numbers above them have not
            // moved.
            quotaHistory = await QuotaHistory.shared.load()
        }
        latency = derived.latency
        hookMetrics = derived.hookMetrics
        claudeSkillBudgetFraction = derived.skillBudgetFraction
        claudeSkillMaxDescChars = derived.skillMaxDescChars
        switches = derived.switches

        // ---- Runtime ----
        phase(.runtime, .running, "Sampling processes…")
        let runtimeStarted = Date()
        await sampleRuntime(force: true)
        phase(.runtime, .done(Date().timeIntervalSince(runtimeStarted)), "\(runtime.processes.count) processes")
        // The condition an idle-CPU number is measured under, and the two cadences that produce it. The 5.5 %
        // this task set out to reduce was measured "with one live session"; a run with none, or with the
        // sampler interval changed in Settings, is not a comparable number and the script has to be able to
        // say so rather than pass or fail for the wrong reason.
        Snapshotter.note(String(format: "runtime procs=%d live=%d orphans=%d  sampler trees=%.1fs full=%.1fs quiet=%.1fs",
                                runtime.processes.count, runtime.liveSessions.count, runtime.orphans.count,
                                preferences.runtimeSampleInterval, ProcessMonitor.fullListInterval,
                                ProcessMonitor.periodicInterval(preferred: preferences.runtimeSampleInterval, hasAgentProcesses: false)))

        // ---- Doctor ----
        phase(.doctor, .running, "Running doctor…")
        let doctorStarted = Date()
        await publish(await diagnoseNow(), scanStartedAt: started)
        phase(.doctor, .done(Date().timeIntervalSince(doctorStarted)), Format.count(findings.count, "finding"))

        // Last, because it reads what every phase above produced. Cheap: the breakdowns are one per project
        // and the only walk is the quota window's own sessions.
        rebuildVerdict()
        // Every recorded fix re-measured against this scan, so a card shows what the number is now.
        await rebuildOutcomes()

        scanIO = GuardedIO.state.report()
        GuardedIO.state.endScan()
        lastRefresh = Date()
        // Only prune obsolete bench entries after a complete scan with no unreadable files, warnings,
        // or deferred protected folders, so a partial scan can never discard live measurements.
        let hasBlockedFolders = folderAccess.values.contains { state in
            switch state { case .waiting, .denied: return true; default: return false }
        }
        if scanIO.unreadable.isEmpty, !hasBlockedFolders,
           inventory.warnings.isEmpty, !inventory.mcpServers.isEmpty {
            let activeIDs = Set(inventory.mcpServers.map(\.id))
            let pruned = BenchStore.pruned(benchResults, keeping: activeIDs, now: lastRefresh ?? Date())
            if pruned.count != benchResults.count {
                benchResults = pruned
                await benchStore.save(pruned)
            }
        }
        // The end of the scan, stamped where it happens. The ready file's own `ready` line is written after a
        // settle that exists so a capture has something to photograph, so it is 2.5 s later and cannot be the
        // number an acceptance test reads.
        // Three fields: elapsed since launch, the scan's own duration in raw seconds, and the same duration
        // as `Format.duration` writes it. The raw number is there because `Format.duration` changes unit with
        // magnitude ("970 ms", "9.7 s", "2 min") and a threshold assertion cannot parse a unit-varying string.
        Snapshotter.note(String(format: "scan-end %.3f  seconds=%.3f  %@", Date().timeIntervalSince(Snapshotter.launchedAt),
                                Date().timeIntervalSince(started),
                                Format.duration(Date().timeIntervalSince(started)) as NSString))
        Self.scanLog.notice("scan-end reason=\(reason.rawValue, privacy: .public) seconds=\(Date().timeIntervalSince(started), privacy: .public)")
        refreshStatus = "Done in \(Format.duration(Date().timeIntervalSince(started)))"
        // What the scan left behind, stamped by the process that owns it. `ps` and Activity Monitor can both
        // be asked from outside, but only from outside: neither can say which scan a number belongs to, and
        // the launch script has to compare like with like across builds. This is the same discipline as the
        // phase lines above — the number is measured where it happens, not inferred from the source.
        Snapshotter.note(String(format: "memory footprint=%.1f MB", Double(Memory.physicalFootprint()) / 1e6))
    }

    /// Publishes a quota reading everywhere that shows one, in one place, so the card, the menu bar and the
    /// verdict cannot describe different readings.
    /// Internal, not private, so a test can drive it with a delivery that never answers.
    func applyQuota(_ local: QuotaSnapshot) async {
        localQuotaRevision &+= 1
        await publishQuota(withLastAntigravityCheck(local))
    }

    /// A local scan can finish while agy is answering, or vice versa. Each source replaces only its
    /// own windows, on the main actor, using the other source's latest result at publication time.
    private func withLastAntigravityCheck(_ local: QuotaSnapshot) -> QuotaSnapshot {
        var merged = local
        merged.windows += quota.windows.filter { $0.agent == .antigravity }
        return merged
    }

    var antigravityCheck: QuotaState.AntigravityCheck { quotaState.antigravityCheck }

    /// Event-driven Antigravity quota check (never an idle timer). Explicit button presses call
    /// `checkAntigravityUsage()` directly and bypass the policy cooldown/backoff.
    @discardableResult
    func scheduleEventAntigravityQuotaCheck(
        trigger: AntigravityQuotaTrigger,
        now: Date = Date(),
        read: (@Sendable (String) async throws -> [QuotaWindow])? = nil
    ) -> Task<Void, Never>? {
        if read == nil, HerdwayApp.isHostingTests || Snapshotter.isScripted { return nil }
        guard eventAntigravityQuotaTask == nil else { return nil }
        let fetcher = read ?? AntigravityQuota.fetch
        eventAntigravityQuotaTask = Task { @MainActor [weak self] in
            defer { self?.eventAntigravityQuotaTask = nil }
            guard let self else { return }
            let ran = await self.runEventAntigravityQuotaCheck(trigger: trigger, now: now, read: fetcher)
            if !ran {
                self.scheduleDeferredAntigravityQuotaCheck(trigger: trigger, now: now, read: read)
            }
        }
        return eventAntigravityQuotaTask
    }

    private func scheduleDeferredAntigravityQuotaCheck(
        trigger: AntigravityQuotaTrigger,
        now: Date,
        read: (@Sendable (String) async throws -> [QuotaWindow])?
    ) {
        if trigger == .surfaceOpened, !isAntigravityQuotaSurfaceVisible { return }
        if deferredAntigravityQuotaTask != nil {
            guard deferredAntigravityQuotaTrigger == .surfaceOpened, trigger != .surfaceOpened else { return }
            deferredAntigravityQuotaTask?.cancel()
            deferredAntigravityQuotaTask = nil
            deferredAntigravityQuotaTrigger = nil
        }
        let hasExecutable = AntigravityQuota.executable(for: inventory.agentStatus(.antigravity)) != nil
        guard let delay = antigravityQuotaPolicy.deferredCooldownDelay(
            trigger: trigger,
            enabled: preferences.autoRefreshAntigravityQuota,
            firstLaunchDone: preferences.firstLaunchDone,
            privacyMode: privacyMode,
            hasExecutable: hasExecutable,
            isChecking: antigravityCheck == .checking,
            now: now
        ) else { return }
        deferredAntigravityQuotaTrigger = trigger
        deferredAntigravityQuotaTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.deferredAntigravityQuotaTask = nil
            self.deferredAntigravityQuotaTrigger = nil
            if trigger == .surfaceOpened, !self.isAntigravityQuotaSurfaceVisible { return }
            self.scheduleEventAntigravityQuotaCheck(trigger: trigger, read: read)
        }
    }

    /// Check eligibility when the queued event actually runs so a later opt-out takes effect.
    @discardableResult
    func runEventAntigravityQuotaCheck(
        trigger: AntigravityQuotaTrigger,
        now: Date = Date(),
        read: @Sendable (String) async throws -> [QuotaWindow]
    ) async -> Bool {
        let hasExecutable = AntigravityQuota.executable(for: inventory.agentStatus(.antigravity)) != nil
        guard antigravityQuotaPolicy.shouldRefresh(
            trigger: trigger,
            enabled: preferences.autoRefreshAntigravityQuota,
            firstLaunchDone: preferences.firstLaunchDone,
            privacyMode: privacyMode,
            hasExecutable: hasExecutable,
            isChecking: antigravityCheck == .checking,
            now: now
        ) else { return false }
        await checkAntigravityUsage(now: now, read: read)
        return true
    }

    func checkAntigravityUsage(
        now: Date = Date(),
        read: @Sendable (String) async throws -> [QuotaWindow] = AntigravityQuota.fetch
    ) async {
        guard antigravityCheck != .checking, !privacyMode,
              let path = AntigravityQuota.executable(for: inventory.agentStatus(.antigravity)) else { return }
        deferredAntigravityQuotaTask?.cancel()
        deferredAntigravityQuotaTask = nil
        deferredAntigravityQuotaTrigger = nil
        quotaState.antigravityCheck = .checking
        do {
            let windows = try await read(path)
            try Task.checkCancellation()
            guard !privacyMode, inventory.agentStatus(.antigravity)?.cliPath == path else {
                quotaState.antigravityCheck = .idle
                return
            }
            var merged = quota
            merged.windows.removeAll { $0.agent == .antigravity }
            merged.windows += windows
            await publishQuota(merged)
            await Task.detached(priority: .utility) { AntigravityQuota.save(windows) }.value
            antigravityQuotaPolicy.recordSuccess(at: windows.first?.fetchedAt ?? now)
            quotaState.antigravityCheck = windows.isEmpty ? .noQuota : .idle
        } catch is CancellationError {
            quotaState.antigravityCheck = .idle
        } catch {
            antigravityQuotaPolicy.recordFailure(at: now)
            quotaState.antigravityCheck = .failed(error as? AntigravityQuota.Failure ?? .unavailable)
        }
    }

    private func publishQuota(_ snapshot: QuotaSnapshot) async {
        quotaRevision &+= 1
        let revision = quotaRevision
        quota = snapshot
        quotaDisplayDate = Date()
        lastQuotaClockCheck = quotaDisplayDate
        refreshMenuQuota()
        // Every reading passes through here, which is the whole of Claude's history: its cache holds one
        // snapshot and Claude Code overwrites it in place, so the only series that can exist is the set of
        // distinct `fetchedAtMs` values Herdway has watched go by. The Codex windows in the same snapshot are
        // recorded too — they are the newest sample of each, ahead of the index walk that reads the rest.
        let history = await QuotaHistory.shared.record(snapshot.windows.compactMap { QuotaSample($0) })
        guard revision == quotaRevision else { return }
        quotaHistory = history
        // The verdict too, or a poll that moved the lead window from 40 % to 92 % left the strip saying 40 %
        // until the next scan: the thirty-second gate in `sampleRuntime` keys on the lead's identity, not its
        // numbers. A scan rebuilds it once at its end, so it is not rebuilt here mid-scan.
        if !isRefreshing {
            await refreshLiveFindings()
            guard revision == quotaRevision else { return }
            if !isRefreshing { rebuildVerdict() }
        }
        notifyQuotaWithoutWaiting(snapshot)
    }

    /// Starts `notifyQuota` and returns. The first notice that is due on a Mac macOS has never been asked about
    /// raises the notification-permission prompt, and `notifyQuota` waits for the person's answer. Awaited from
    /// the scan's first phase — or from the poll that keeps the menu bar current — that wait *was* the scan: the
    /// window sat on "Reading quota windows…" behind a system alert it may not have been looking at, refresh was
    /// disabled, and Live Runtime and the menu-bar quota froze with it. `isNotifyingQuota` keeps two of these from
    /// running at once, and a notice macOS has not accepted is retried by the next reading.
    private func notifyQuotaWithoutWaiting(_ snapshot: QuotaSnapshot) {
        Task { [weak self] in await self?.notifyQuota(snapshot) }
    }

    /// Says, once, what a fresh reading makes true — a window ran low, is nearly used up, or a window that ran
    /// low has a reset to wait for. `QuotaNotifier` decides; this posts and remembers.
    ///
    /// Nothing is said before the welcome has been answered, from a scripted run, or with the setting off —
    /// but the ledger still moves in those cases, so switching the setting on later does not replay old news.
    /// macOS is asked for permission the first time a notice is actually due, which is the one moment the
    /// question explains itself; a refusal leaves the ledger where it was, so allowing Herdway later in
    /// System Settings takes effect at the next fresh reading.
    func notifyQuota(_ snapshot: QuotaSnapshot) async {
        // Permission can remain unanswered while a window refills or reaches a higher warning level. Keep
        // the newest reading and process it as soon as the suspended pass resumes, rather than losing that
        // poll and posting the old warning with its old reset time.
        pendingQuotaNotice = snapshot
        guard !isNotifyingQuota else { return }
        isNotifyingQuota = true
        defer { isNotifyingQuota = false }
        while let next = pendingQuotaNotice {
            pendingQuotaNotice = nil
            await postQuotaNotices(next)
        }
    }

    private func postQuotaNotices(_ snapshot: QuotaSnapshot) async {
        // An unchanged headless poll leaves the UI clock frozen. Judge warnings against the
        // current poll so a previously denied warning cannot arrive after its reading expired.
        let decisionDate = max(quotaDisplayDate, snapshot.readAt ?? .distantPast)
        let started = ContinuousClock.now
        var decision = QuotaNotifier.decide(snapshot, ledger: noticeLedger, at: decisionDate)
        guard preferences.notifyQuota, preferences.firstLaunchDone, !Snapshotter.isScripted else {
            // Remember suppressed warnings so enabling notices does not replay them. A scheduled entry,
            // however, names a real system request, never one we merely decided we could schedule.
            noticeLedger.delivered = decision.ledger.delivered
            if !preferences.notifyQuota && !Snapshotter.isScripted { await cancelScheduledQuotaNotices() }
            if !Snapshotter.isScripted { await noticeStore.save(noticeLedger) }
            return
        }
        // Cancellation needs no permission and must still happen if macOS has since denied new notices.
        await noticeDelivery.cancel(decision.cancel)
        for id in decision.cancel { noticeLedger.scheduled[id] = nil }
        noticeLedger.prune(before: decisionDate.addingTimeInterval(-QuotaNotifier.memory))
        // A reset whose time has passed has been announced: kept as said, as `QuotaNotifier.decide` keeps it, so the
        // same period's notice is not booked again from a reading whose reset time crept forward.
        for (id, reset) in noticeLedger.scheduled where reset <= decisionDate {
            noticeLedger.scheduled[id] = nil
            noticeLedger.delivered[id] = reset
        }
        guard !decision.deliver.isEmpty || !decision.schedule.isEmpty else {
            await noticeStore.save(noticeLedger)
            return
        }
        let allowed = await noticeDelivery.requestAuthorization()
        noticeAuthorization = await noticeDelivery.authorization()
        guard allowed, preferences.notifyQuota, pendingQuotaNotice == nil else {
            await noticeStore.save(noticeLedger)
            return
        }
        // Permission can remain open past the reading's freshness limit or the quota's reset.
        // Advance even if no display tick ran while waiting, and keep an explicitly newer quota clock.
        let elapsed = started.duration(to: .now).components
        let now = max(quotaDisplayDate, decisionDate.addingTimeInterval(Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18))
        decision = QuotaNotifier.decide(snapshot, ledger: noticeLedger, at: now)
        for notice in decision.deliver {
            guard preferences.notifyQuota, pendingQuotaNotice == nil else { break }
            guard await noticeDelivery.post(notice) else { continue }
            // An immediate request can still be pending when acceptance returns. Remove it on opt-out;
            // macOS may already have displayed its banner, which cancellation cannot take back.
            if !preferences.notifyQuota { await noticeDelivery.cancel([notice.id]) }
            noticeLedger.delivered[notice.id] = decision.ledger.delivered[notice.id]
            if notice.kind == .exhausted {
                // A jump over both thresholds is one warning. Only suppress the lower one once that
                // warning was actually accepted, otherwise the next pass must be able to retry it.
                let lowID = "low|" + notice.id.dropFirst("exhausted|".count)
                noticeLedger.delivered[lowID] = decision.ledger.delivered[lowID]
            }
        }
        for notice in decision.schedule {
            guard preferences.notifyQuota, pendingQuotaNotice == nil else { break }
            let accepted = await noticeDelivery.post(notice)
            // The toggle can change while macOS is accepting this request. Cancel that late arrival too.
            if accepted && !preferences.notifyQuota { await noticeDelivery.cancel([notice.id]) }
            else if accepted { noticeLedger.scheduled[notice.id] = notice.deliverAt }
        }
        await noticeStore.save(noticeLedger)
    }

    /// Settings calls this immediately on opt-out, even when the quota has not changed since its last read.
    func quotaNoticePreferenceChanged() async {
        guard !preferences.notifyQuota else { return }
        await cancelScheduledQuotaNotices()
    }

    private func cancelScheduledQuotaNotices() async {
        let ids = noticeLedger.scheduled.keys.sorted()
        noticeLedger.scheduled.removeAll()
        await noticeDelivery.cancel(ids)
        await noticeStore.save(noticeLedger)
    }

    /// A click on a notice: the app to the front, its window back if it was closed, the Overview at the quota
    /// card. Opening the bundle through the workspace is the one call that reopens a closed `Window` scene
    /// from outside a view; `openWindow` lives in the environment and the model has none.
    func openFromNotice() {
        navigate(to: .overview, anchor: OverviewVerdict.quotaCardAnchor)
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Registers or removes the login item and reads back what macOS says about it.
    func setLoginItem(_ on: Bool) {
        availability.ownerChoseLogin()
        do {
            try LoginItem.set(on)
            loginItemMessage = nil
        } catch {
            loginItemMessage = "macOS refused: \(error.localizedDescription)"
        }
        loginItemState = LoginItem.state
    }

    /// Reads the two states Settings shows, when it opens. Both are questions to macOS, not to Herdway's own state.
    func refreshSystemStates() async {
        let state = LoginItem.state
        // A registration already present is an owner choice, including one later removed in System Settings.
        if state == .on || state == .requiresApproval { availability.defaults.set(true, forKey: HerdwayAvailability.loginChoiceKey) }
        if loginItemState == .on && state == .off { availability.ownerChoseLogin() }
        if loginItemState != state { loginItemState = state }
        let authorization = await noticeDelivery.authorization()
        if noticeAuthorization != authorization { noticeAuthorization = authorization }
    }

    /// Permission and the global notes switch are read at most once per heartbeat, away from view rendering.
    func refreshAvailability() async {
        guard !checkingAvailability else { return }
        checkingAvailability = true
        defer { checkingAvailability = false }
        await refreshSystemStates()
        let notesEnabled = (try? await projectMemoryClient.workNotesEnabled()) == true
        if notesEnabledForQuit != notesEnabled { notesEnabledForQuit = notesEnabled }
        guard !availability.hasLoginChoice, loginItemState == .off,
              !HerdwayApp.isHostingTests, !Snapshotter.isScripted else { return }
        guard availability.shouldRegisterLogin(notesOn: notesEnabledForQuit, state: loginItemState) else { return }
        do {
            try LoginItem.set(true)
            availability.didAutoRegisterLogin()
            loginItemState = LoginItem.state
            loginItemMessage = nil
        } catch {
            // Do not repeat a refused registration on every tick; the existing Settings action is retryable.
            availability.didAutoRegisterLogin()
            availability.ownerChoseLogin()
            loginItemMessage = "macOS refused: \(error.localizedDescription)"
        }
    }

    private func quotaDetail(_ snapshot: QuotaSnapshot) -> String {
        "\(snapshot.windows.count) window\(snapshot.windows.count == 1 ? "" : "s")"
    }

    private func grantedFoldersSummary() -> String {
        let granted = folderAccess.filter { if case .granted = $0.value { return true } else { return false } }
        let denied = folderAccess.filter { if case .denied = $0.value { return true } else { return false } }
        // Said out loud, because "2 folders granted" on a Mac with three of them is otherwise indistinguishable
        // from one that was silently refused.
        let unasked = folderAccess.filter { if case .notNeeded = $0.value { return true } else { return false } }
        let skipped = unasked.isEmpty ? "" : " · \(unasked.count) not asked for"
        if !denied.isEmpty { return "\(denied.count) folder\(denied.count == 1 ? "" : "s") refused by macOS\(skipped)" }
        if granted.isEmpty { return unasked.isEmpty ? "nothing to ask for" : "nothing to ask for\(skipped)" }
        return "\(granted.count) folder\(granted.count == 1 ? "" : "s") granted\(skipped)"
    }

    /// Synchronous setup for fixtures that assign sessions directly. Runtime callers publish the index
    /// and its prepared summaries together through publishSessionIndex.
    func rebuildCoverage() {
        // Synchronous fixture setup. Runtime publication uses publishSessionIndex below.
        sessionPresentationGeneration &+= 1
        applySessionPresentation(SessionPresentation.build(.init(index: sessions,
                                 removed: fixRecords.flatMap { $0.removedSessions ?? [] }, git: git, memoryScopes: memoryScopes, memoryLabels: memoryLabels, live: runtime.liveSessions, reviews: reviews, minimumTurnSeconds: Double(preferences.liveFinishedMinutes) * 60)))
    }

    /// Keeps the previous index usable while summaries are prepared. Publish the records and their totals
    /// together; a cancelled detail read, newer scan, or newer publication cannot overwrite them later.
    @discardableResult
    func publishSessionIndex(_ index: SessionIndex, revision: UInt64? = nil,
                             prepare: @Sendable (SessionPresentation.Input) async -> SessionPresentation = SessionPresentation.prepare) async -> Bool {
        if let revision, revision < sessionIndexRevision { return false }
        sessionPresentationGeneration &+= 1
        let generation = sessionPresentationGeneration, scan = scanGeneration, previousRevision = sessionIndexRevision
        while !Task.isCancelled {
            let input = SessionPresentation.Input(index: index, removed: fixRecords.flatMap { $0.removedSessions ?? [] }, git: git, memoryScopes: memoryScopes, memoryLabels: memoryLabels, live: runtime.liveSessions, reviews: reviews, minimumTurnSeconds: Double(preferences.liveFinishedMinutes) * 60)
            let prepared = await prepare(input)
            guard !Task.isCancelled, generation == sessionPresentationGeneration,
                  scan == scanGeneration, previousRevision == sessionIndexRevision else { return false }
            // A recheck, dismissal or live turn can change while preparing. Rebuild from the current answers.
            guard input.git == git, input.removed == fixRecords.flatMap({ $0.removedSessions ?? [] }),
                  input.memoryScopes == memoryScopes, input.memoryLabels.excluded == memoryLabels.excluded,
                  input.live == runtime.liveSessions, input.reviews == reviews,
                  input.minimumTurnSeconds == Double(preferences.liveFinishedMinutes) * 60 else { continue }
            sessionState.snapshot = .init(index: index, presentation: prepared, revision: revision ?? sessionIndexRevision)
            return true
        }
        return false
    }

    /// A verified flush retry can return the index already on screen. Keep its successful
    /// acknowledgement without rebuilding every history summary or superseding a newer publication.
    /// Revision zero can also mean a cache has not been published yet, so it still takes the full path.
    @discardableResult
    func publishWorkNotePass(_ pass: SessionIndexer.Pass,
                             prepare: @Sendable (SessionPresentation.Input) async -> SessionPresentation = SessionPresentation.prepare) async -> Bool {
        guard !Task.isCancelled, pass.revision >= sessionIndexRevision else { return false }
        if pass.reindexed == 0, pass.revision > 0, pass.revision == sessionIndexRevision { return true }
        return await publishSessionIndex(pass.index, revision: pass.revision, prepare: prepare)
    }

    private func applySessionPresentation(_ prepared: SessionPresentation) {
        sessionState.snapshot = .init(index: sessions, presentation: prepared, revision: sessionIndexRevision)
    }

    /// The activity calendar from the index and the coverage just built. Cheap enough to run per scan — one pass
    /// over the records and ninety-one cells — and never run by a view.
    func rebuildActivity(now: Date = Date()) {
        activity = ActivityCalendar.build(records: sessions.sessions, history: historyCoverage,
                                          indexedAt: sessions.indexedAt, now: now, calendar: .current)
    }

    /// The single Sessions entry point. A route replaces every prior condition as one value.
    func openSessions(_ query: SessionQuery, reveal: SessionRecord.ID? = nil) {
        sessionQuery = query
        if let reveal, let record = sessions.record(id: reveal) {
            if record.isChild { sessionQuery.hideChildRuns = false }
            if record.isEmptyRun { sessionQuery.showEmpty = true }
        }
        sessionSelection = reveal
        sessionNavigationRevision &+= 1
        navigate(to: .sessions)
    }

    func openSession(id: SessionRecord.ID) {
        let cleared = sessionQuery.conditions().filter {
            $0.condition != .spawned && $0.condition != .empty
        }.map(\.label) + (sessions.record(id: id).map { record in
            (record.isChild && sessionQuery.hideChildRuns ? ["Spawned runs hidden"] : [])
            + (record.isEmptyRun && !sessionQuery.showEmpty ? ["Empty runs hidden"] : [])
        } ?? [])
        openSessions(SessionQuery(), reveal: id)
        if !cleared.isEmpty {
            let notice = "Opened session. Cleared filters: " + cleared.joined(separator: " · ")
            noticeRecordID = nil
            actionNotice = notice
            HerdwayAccessibility.announce(notice)
        }
    }

    func openSessions(chip: SessionChip?, project: String? = nil, sessionIDs: [String]? = nil,
                      label: String? = nil, source: String? = nil) {
        openSessions(SessionQuery(project: SessionProjectScope(project: project), chip: chip,
                                  exact: sessionIDs.map { .init(ids: Set($0), label: label ?? "Listed sessions") },
                                  source: source ?? (project == nil ? "Overview" : "Projects")))
    }

    func openSessions(on day: Date) {
        openSessions(SessionQuery(day: activity.calendar.startOfDay(for: day), source: "Overview"))
    }

    func openSessions(in project: String) {
        openSessions(scope: .folder(ProjectAssembler.normalize(project)))
    }

    func openSessions(scope: SessionProjectScope, reveal: SessionRecord.ID? = nil) {
        openSessions(SessionQuery(project: scope, source: "Projects"), reveal: reveal)
    }

    /// The Overview's verdict strip, from the same values the sections read: the per-project latency
    /// breakdowns, the startup forecast, the cross-agent totals over the common window, and the cached quota
    /// window with the session that spent most of it.
    ///
    /// Called wherever those inputs are assigned — the end of a scan and the end of a bench — so the strip and
    /// the tables below it can never describe different scans.
    func rebuildVerdict() {
        let started = Date()
        defer { verdictBuildSeconds = Date().timeIntervalSince(started) }
        let now = quotaDisplayDate
        overviewStartup = OverviewStartup.select(forecasts: forecasts, tallies: agentTallies)
        verdict = OverviewVerdict.build(latency: Array(latency.values),
                                        startupMedian: overviewStartup?.measuredMedian,
                                        startupSplit: overviewStartup?.claudeSplit,
                                        contextWindow: overviewStartup?.contextWindow ?? 0,
                                        totals: comparableTotals, commonDays: historyCoverage.commonDays,
                                        quota: quota, spender: quota.lead(at: now).flatMap { quotaSpender(in: $0.window) },
                                        now: now, startupAgent: overviewStartup?.agent ?? .claude,
                                        startupProjects: overviewStartup?.projects ?? 0,
                                        week: recordedFacts.week)
    }

    /// Rebuilds the menu-bar title from the current reading.
    ///
    /// Cheap by construction — a sort of at most a handful of windows and some string work — and it assigns
    /// only when the visible string changes, so the status item is invalidated no more often than its text
    /// actually differs. It is deliberately not gated on the preference: the label decides whether to show
    /// the title, and gating the build too left a stale title behind whenever the extra was switched off and
    /// on again.
    func refreshMenuQuota(at now: Date? = nil) {
        let next = MenuQuota.build(quota, at: now ?? quotaDisplayDate, style: preferences.menuBarStyle)
        if next != menuQuota { menuQuota = next }
    }

    /// The largest spender inside one quota window, as the quota card ranks them: the same `RunTree` groups, the
    /// same ranking and the same denominator, so the sentence and the card cannot state different shares for the
    /// same session.
    ///
    /// It used to take `rows.first` — the row the card ranks first, by price where every record is priced — and
    /// then divide its *tokens* by the token total. So the card showed that row's cost share and the sentence
    /// showed its token share, two different percentages for one row; and the row named was not the largest by
    /// the number the sentence printed. Both now come from `QuotaBurn`, which owns the rule.
    private func quotaSpender(in window: QuotaWindow) -> OverviewVerdict.QuotaSpender? {
        let burn = burn(in: window)
        guard let top = burn.rows.first else { return nil }
        let share = burn.share(top)
        guard share > 0 else { return nil }
        // A row whose project Herdway does not have is still the largest spender, and the share is still
        // measured — so the clause is kept and the name is not invented. It used to read "the largest share
        // went to /", which is `URL(fileURLWithPath: "").lastPathComponent` and not a place on anyone's Mac.
        return OverviewVerdict.QuotaSpender(project: top.session.associatedProjectName,
                                            session: top.session.title.nonEmpty,
                                            share: share, basis: burn.basis)
    }

    /// Everything that comes out of `~/.claude.json` plus the agents' cached quota windows.
    ///
    /// One function so all of it is built once, off the main actor, from one read of the state file.
    /// `ClaudeConfig` holds `[String: Any]` and is `@unchecked Sendable`; it is created and consumed entirely
    /// inside this call so none of those dictionaries crosses an isolation boundary.
    struct ClaudeDerived: Sendable {
        /// nil when the caller already has a current reading and asked not to pay for another.
        var quota: QuotaSnapshot?
        var latency: [String: LatencyBreakdown] = [:]
        var hookMetrics: [ProjectHookMetrics] = []
        var skillBudgetFraction: Double = 0.01
        var skillMaxDescChars: Int = 1536
        var switches: [SwitchRecord] = []
    }

    nonisolated static func claudeDerived(inventory: Inventory, bench: [String: MCPBenchResult], sessions: SessionIndex,
                                          forecasts: [String: ContextForecast], quota: Bool = true) -> ClaudeDerived {
        let claude = ClaudeConfig()
        return ClaudeDerived(quota: quota ? QuotaReader.read(claude: claude, sessions: sessions) : nil,
                             latency: latencyBreakdowns(inventory: inventory, bench: bench, projectEntries: claude.projectEntries),
                             hookMetrics: hookMetrics(projectEntries: claude.projectEntries),
                             skillBudgetFraction: claude.skillListingBudgetFraction,
                             skillMaxDescChars: claude.skillListingMaxDescChars,
                             switches: SwitchInventory.build(inventory: inventory, sessions: sessions, bench: bench, forecasts: forecasts,
                                                             claude: claude, codex: CodexConfig(),
                                                             environment: LoginEnvironment.shared.environment))
    }

    /// Per project: where the last Claude Code session's time went, from `~/.claude.json`, plus the measured cold start of the MCP servers it loads.
    /// Hook time comes from `hook_duration_ms` (every hook event), not from the pre-tool family alone.
    /// `projectEntries` is a parameter so the hook-family selection and the API-time guard can be pinned by a
    /// fixture; reading `~/.claude.json` directly made both untestable, and a regression in either left the
    /// whole suite green.
    nonisolated static func latencyBreakdowns(inventory inv: Inventory, bench: [String: MCPBenchResult],
                                              projectEntries: [String: [String: Any]]? = nil) -> [String: LatencyBreakdown] {
        var out: [String: LatencyBreakdown] = [:]
        for (path, e) in projectEntries ?? ClaudeConfig().projectEntries {
            let api = e.double("lastAPIDuration") ?? 0
            let metrics = e["lastSessionMetrics"] as? [String: Any]
            let families = HookFamilies(metrics: metrics)
            let charged = families.charged
            let tool = e.double("lastToolDuration") ?? 0, wall = e.double("lastDuration") ?? 0
            // A session whose API time was not recorded still has a story to tell: a session can spend 10.5 s
            // in hooks with `lastAPIDuration` at 0, and requiring API time hid its latency breakdown card.
            guard api > 0 || tool > 0 || wall > 0 || charged != nil else { continue }
            let servers = CapabilityResolver.mcp(in: inv, agent: .claude, project: path).filter { $0.state.isAvailable }.map(\.server)
            let measured = servers.compactMap { CapabilityResolver.benchResult(bench[$0.id], for: $0, requiresFingerprint: inv.capabilityPolicies != nil) }.filter(\.ok)
            out[path] = LatencyBreakdown(projectPath: path, sessionId: e.string("lastSessionId"), when: e.double("lastStartTime").map { Date(timeIntervalSince1970: $0 / 1000) },
                                         apiMs: api, apiWithoutRetriesMs: e.double("lastAPIDurationWithoutRetries") ?? api, toolMs: tool, wallMs: wall,
                                         hookMs: charged?.totalMs ?? 0, hookCount: charged?.count ?? 0, hookSource: families.chargedSource,
                                         preToolHookMs: families.preTool?.totalMs ?? 0, preToolHookCount: families.preTool?.count ?? 0,
                                         mcpColdStartMs: measured.reduce(0) { $0 + $1.initializeMs }, mcpServersMeasured: measured.count,
                                         mcpServersUnmeasured: servers.count - measured.count,
                                         // Absent and zero are different facts, and `?? 0` above cannot tell
                                         // them apart, so the key's presence is carried separately: the card
                                         // may say "Claude Code wrote 0" only where Claude Code wrote one.
                                         apiDurationRecorded: e["lastAPIDuration"] != nil)
        }
        return out
    }

    /// Whether an enabled stdio server is due for an automatic bench.
    ///
    /// Keyed on the server's own configuration, never on the modification time of the file that holds it. A
    /// Claude Code MCP server is declared in `~/.claude.json` — that is where `claude mcp add` writes both
    /// user- and local-scope servers — and Claude Code rewrites that file after every session. An mtime rule
    /// was therefore true on essentially every scan, so the automatic bench spawned every configured server
    /// again on the very rescan Claude Code's own write had triggered: a real process per server, with
    /// whatever side effects it has, several times an hour.
    ///
    /// A result from before the fingerprint was recorded carries nil and is re-benched once, which is what
    /// gives it one.
    ///
    /// A name approved in Claude Code can outlive its folder trust. The same rule as the manual
    /// bulk check must hold for every automatic launch, including a local server in ~/.claude.json.
    nonisolated static func benchIsDue(_ s: MCPServerRecord, result: MCPBenchResult?, now: Date = Date()) -> Bool {
        guard s.configurationState.isAvailable, s.transport == .stdio, s.commandFound else { return false }
        guard !s.requiresCheckApproval else { return false }
        guard let r = result else { return true }
        if r.configFingerprint != MCPBench.configFingerprint(s) { return true }
        return now.timeIntervalSince(r.date) > MCPBench.freshnessInterval || r.date > now
    }

    /// Benches every enabled stdio server that has no result, or whose configuration changed since the last one.
    /// HTTP servers stay manual: the request may need OAuth or count against a quota.
    ///
    /// Never before the welcome has been answered. Starting a person's servers is the one thing Herdway does on its
    /// own that they did not ask for, and it used to happen on the first launch before anything had said it would.
    func autoBenchIfNeeded() async {
        guard Self.mayBenchOnItsOwn(preferences) else { return }
        guard !isRefreshing else { autoBenchDue = true; return }
        // A person's own bench, from the MCP screen, is running: it ends without asking what is due, so the check is
        // left for it (`bench`). Turned away and forgotten, a server added meanwhile waited for the next file change.
        guard !isBenching else { autoBenchDue = true; return }
        // More than once: a scan that finished while a bench ran met `isBenching` and returned, having already
        // cleared its own reminder (`autoBenchDue`), so a server added meanwhile — a `claude mcp add` — was
        // due when the run ended and nothing said so until the next file change. Bounded, and a failed result is not
        // due again for a day (`benchIsDue`), so a server that will not start cannot keep this going.
        var refused = Set<String>()
        for _ in 0..<3 {
            guard !Task.isCancelled, Self.mayBenchOnItsOwn(preferences) else { return }
            guard !isRefreshing else { autoBenchDue = true; return }
            guard let candidates = await resolvedBenchCandidates(context: .all) else { return }
            // Resolution can take time on a large inventory. A scan, another bench, or an opt-out can
            // arrive while it runs; recheck them before selecting or launching any server.
            guard Self.mayBenchOnItsOwn(preferences) else { return }
            guard !isRefreshing, !isBenching else { autoBenchDue = true; return }
            let due = candidates.filter { !refused.contains($0.id) && Self.benchIsDue($0, result: benchResults[$0.id]) }
            guard !due.isEmpty else { return }
            refused.formUnion(await bench(due, automatic: true))
        }
    }

    /// The Doctor over everything the model holds now. One call for the four places that re-diagnose — the end
    /// of a scan, the end of a bench, and both sides of a process stop — so an input added to the Doctor cannot
    /// reach three of them and miss the fourth.
    func diagnoseNow() async -> [DoctorFinding] {
        let fresh = await doctor.diagnose(inventory: inventory, sessions: sessions, forecasts: forecasts, bench: benchResults, disk: disk,
                                         runtime: runtime, latency: latency, quota: quota, autoBench: Self.mayBenchOnItsOwn(preferences),
                                         stoppedWithEdits: editFacts.stopped, memoryClient: projectMemoryClient)
        // A quota poll or an inspector's git pass can land while the actor is diagnosing the older values.
        // Reconcile from current snapshots off-main too: quota attribution builds and sorts run trees.
        while true {
            let currentQuota = quota, index = sessions, stopped = editFacts.stopped
            let reading = quotaRevision, version = sessionState.version
            let worker = Task.detached(priority: .userInitiated) {
                DoctorEngine.updatingLiveFindings(fresh, quota: currentQuota, sessions: index, stoppedWithEdits: stopped)
            }
            let updated = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            if Task.isCancelled || (reading == quotaRevision && version == sessionState.version) { return updated }
        }
    }

    /// A poll and Check again update only the findings their in-memory evidence governs. They must not
    /// reread configuration files or rerun the whole Doctor on every quota tick.
    func refreshLiveFindings(build: @escaping @Sendable ([DoctorFinding], QuotaSnapshot, SessionIndex, [StoppedWithEdits]) -> [DoctorFinding]
                             = DoctorEngine.updatingLiveFindings) async {
        guard !isRefreshing else { return }
        let previous = findings, currentQuota = quota, index = sessions, stopped = editFacts.stopped
        let scan = scanGeneration, version = sessionState.version, reading = quotaRevision
        let worker = Task.detached(priority: .utility) { build(previous, currentQuota, index, stopped) }
        let fresh = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        // A poll may finish behind a newer scan, detail publication, quota reading or Doctor result.
        guard !Task.isCancelled, !isRefreshing, scan == scanGeneration, version == sessionState.version,
              reading == quotaRevision, findings == previous else { return }
        await publish(fresh)
    }

    /// The automatic bench's permission: the welcome was answered, and the answer (or Settings since) said yes.
    static func mayBenchOnItsOwn(_ preferences: Preferences) -> Bool {
        preferences.firstLaunchDone && preferences.autoBenchStdio
    }

    private func applyDiskSizes() {
        inventory.agents = inventory.agents.map { var a = $0; a.dataSizeBytes = disk.perAgent[a.kind] ?? a.dataSizeBytes; return a }
    }

    func startRuntimeSampling() {
        runtimeTask?.cancel()
        runtimeTask = Task { [weak self] in
            while !Task.isCancelled {
                // The launch scan has already forced a full reading. Sleep first so starting the sampler
                // does not immediately repeat that work. When no agent process exists, only the next full
                // discovery pass is useful; live agent trees keep the person's chosen interval.
                guard let interval = self?.runtimeSamplingInterval else { return }
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                // A refresh forces its own whole-machine sample near the end. The periodic one adds no
                // information during that scan and can otherwise overlap its in-flight process reading.
                guard let self else { return }
                if !self.isRefreshing { await self.sampleRuntime() }
            }
        }
    }

    private var runtimeSamplingInterval: TimeInterval {
        ProcessMonitor.periodicInterval(preferred: preferences.runtimeSampleInterval,
                                        hasAgentProcesses: !runtime.processes.isEmpty,
                                        uiVisible: hasVisibleUISurface)
    }

    /// `force` asks for the whole process list rather than the agent trees the last full pass found.
    ///
    /// The periodic sampler does not: between full passes it re-reads the sixteen rows the Live Runtime table
    /// draws, which is the cadence that table needs, and leaves the 2,836-row walk to every tenth pass. The
    /// scan's runtime phase and the re-sample after a Quit both force one, because both are answering a
    /// question about the whole machine — what is running, and whether the orphan is gone.
    /// Whether the quota clock moves: every 30 s, and at once when the Mac's clock went back. Measured from a moment
    /// ahead of the clock, the interval stayed negative for as long as it had been set back, and every countdown,
    /// freshness and reset-passed state stood still at a time that had not come.
    nonisolated static func quotaClockIsDue(now: Date, shown: Date) -> Bool {
        let elapsed = now.timeIntervalSince(shown)
        return elapsed >= 30 || elapsed < 0
    }

    func sampleRuntime(force: Bool = false) async {
        // A scan and a timer can meet while the actor is awaiting its provider. Periodic work coalesces;
        // a deliberate full sample waits so its caller still gets a fresh result after a process stop.
        if samplingRuntime {
            guard force else { return }
            while samplingRuntime {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
            }
        }
        samplingRuntime = true
        defer { samplingRuntime = false }
        let availabilityNow = Date()
        if availabilityNow.timeIntervalSince(availability.lastHeartbeat) >= 60 || availabilityNow < availability.lastHeartbeat {
            writerHeartbeat(now: availabilityNow)
            Task { [weak self] in await self?.refreshAvailability() }
        }
        let clockNow = Date()
        if Self.quotaClockIsDue(now: clockNow, shown: lastQuotaClockCheck) {
            lastQuotaClockCheck = clockNow
            // Advance the visible clock only when a window or menu popover is on screen. While headless,
            // keep the menu-bar item accurate via `refreshMenuQuota(at:)` without triggering invisible
            // SwiftUI layout passes on the closed main window.
            if hasVisibleUISurface { quotaDisplayDate = clockNow }
            refreshMenuQuota(at: clockNow)
            let lead = quota.lead(at: clockNow)
            let key = lead?.verdictKey
            if verdict.quotaLeadKey != key {
                quotaDisplayDate = clockNow
                rebuildVerdict()
            }
            if let builtFor = activity.today,
               !Calendar.current.isDate(builtFor, inSameDayAs: clockNow)
                || activity.calendar.timeZone.identifier != TimeZone.current.identifier {
                quotaDisplayDate = clockNow
                await publishSessionIndex(sessions) { input in
                    var input = input
                    input.now = clockNow
                    return await SessionPresentation.prepare(input)
                }
                rebuildVerdict()
            }
        }
        let snap = await processMonitor.sample(inventory: inventory, sessions: sessions, force: force)
        applyRuntime(snap)
    }

    /// Publishes a runtime sample: the snapshot itself, the two facts other screens read from it, and whatever
    /// the sample makes worth saying (T81, T82). Separate from `sampleRuntime` so a fixture can drive it; a real
    /// sample reads this Mac's own processes.
    func applyRuntime(_ sampled: RuntimeSnapshot, now: Date = Date()) {
        var snap = sampled
        // The app above each session's process, looked up once per pid.
        var hosts: [Int32: LiveHostApp?] = [:]
        for i in snap.liveSessions.indices {
            guard let pid = snap.liveSessions[i].pid else { continue }
            let host = hostCache[pid] ?? hostResolver(pid)
            hosts[pid] = host
            snap.liveSessions[i].hostApp = host
        }
        hostCache = hosts
        // Decide before the watched turn length is written into the snapshot: the notifier must be able to tell
        // the agent's own figure from the one this watch measured.
        let decision = LiveNotifier.decide(snap.liveSessions, watch: liveWatch, settings: preferences.liveNoticeSettings,
                                           frontmost: snap.liveSessions.isEmpty ? nil : frontmostApp(), room: roomSource, now: now)
        liveWatch = decision.watch
        for i in snap.liveSessions.indices {
            let key = snap.liveSessions[i].watchKey
            // What only the watch knows, written onto the session the screens draw: the length of a Claude turn
            // it saw whole, and whether the wait now showing began over running work.
            if snap.liveSessions[i].turn?.phase == .ready, snap.liveSessions[i].turn?.ranFor == nil {
                let watched = liveWatch.watchedTurnLength(of: key)
                snap.liveSessions[i].turn?.ranFor = watched
            }
            // Claude Code stamps `statusUpdatedAt` each time it goes back to busy, so "Working · 5 s" followed every
            // answered prompt of a turn twenty minutes old. The watch carries the turn's start through its waits;
            // Codex's stamp is already the turn's own start (review, 2026-10-04).
            if snap.liveSessions[i].agent == .claude, snap.liveSessions[i].turn?.phase == .working,
               let start = liveWatch.workingSince(of: key), start < (snap.liveSessions[i].turn?.since ?? .distantFuture) {
                snap.liveSessions[i].turn?.since = start
            }
            snap.liveSessions[i].waitStoppedWork = liveWatch.waitStoppedWork(of: key)
        }
        let liveChanged = runtime.liveSessions.map(\.state) != snap.liveSessions.map(\.state)
        let endedSources = SessionIndexer.endedWorkNoteSources(previous: runtime.liveSessions, current: snap.liveSessions)
        let priorLiveByKey = Dictionary(runtime.liveSessions.map { ($0.watchKey, $0) }, uniquingKeysWith: { _, latest in latest })
        let otherHitLimit = snap.liveSessions.contains { session in
            guard session.agent == .claude || session.agent == .codex else { return false }
            let nowLimit = RoomElsewhere.ending(of: session.state)?.kind == .limit
            let wasLimit = priorLiveByKey[session.watchKey].flatMap { RoomElsewhere.ending(of: $0.state)?.kind } == .limit
            return nowLimit && !wasLimit
        }
        runtime = snap
        if endedSources.contains(where: { $0.agent == .antigravity }) {
            scheduleEventAntigravityQuotaCheck(trigger: .antigravityTurnEnded, now: now)
        } else if otherHitLimit {
            scheduleEventAntigravityQuotaCheck(trigger: .otherAgentHitLimit, now: now)
        }
        if ownsNoteWriter, notesEnabledForQuit { queueWorkNoteRefresh(endedSources) }
        if !HerdwayApp.isHostingTests, !Snapshotter.isScripted, liveChanged || now.timeIntervalSince(statusPublishedAt) >= 15 {
            statusPublishedAt = now
            let value = LocalStatus(quota: quota, runtime: snap, doctor: hasLanded(.doctor) ? nextUp.count : nil,
                                    notes: writerManager == nil ? nil : notesEnabledForQuit, now: now)
            Task(priority: .utility) { await StatusCache.shared.write(value) }
        }
        if liveChanged || Date().timeIntervalSince(followupUpdatedAt) >= 60 { Task { await refreshFollowups() } }
        Task { [weak self] in
            guard let self, ownsNoteWriter else { return }
            await WorkNoteRunner.shared.observe(workNoteInput(), client: projectMemoryClient,
                onChange: { [weak self] in if let self { await self.memoryDidSync() } })
        }
        if liveSessionCount != snap.liveSessions.count { liveSessionCount = snap.liveSessions.count }
        let waiting = snap.liveSessions.orderedByState.waitingForYou.map(\.shortName)
        if waitingForYou != waiting { waitingForYou = waiting }
        if !decision.withdraw.isEmpty, !(HerdwayApp.isHostingTests && noticeDelivery is SystemNoticeDelivery) {
            let delivery = noticeDelivery
            Task { await delivery.withdraw(decision.withdraw) }
        }
        if !privacyMode, !decision.deliver.isEmpty { notifyLiveWithoutWaiting(decision.deliver, decidedAt: now) }
    }

    func workNoteInput() -> WorkNoteRunInput {
        WorkNoteRunInput(records: sessions.sessions, roots: recordedFacts.roots, git: git,
            live: runtime.liveSessions, refreshing: Set(unindexedWorkNoteSources.keys), checkGitForEdits: preferences.checkGitForEdits)
    }

    /// Apply an acknowledged settings write immediately; the availability heartbeat is only a
    /// backstop for changes made outside this view. Turning off also releases stale suppression.
    func workNotesSettingChanged(enabled: Bool) {
        notesEnabledForQuit = enabled
        continueLocations.invalidateAll()
        if !enabled {
            workNoteRefreshToken = UUID()
            workNoteRefreshTask?.cancel()
            workNoteRefreshTask = nil
            pendingWorkNoteSources.removeAll()
            unindexedWorkNoteSources.removeAll()
            recentWorkNotesPending = false
        }
        memoryDidSync()
    }

    /// Uses the quota poll's existing cadence even when file-change refresh is switched off.
    func queueRecentWorkNoteRefresh() {
        guard ownsNoteWriter, notesEnabledForQuit else { return }
        let cutoff = Date().addingTimeInterval(-72 * 3600)
        let live = Set(runtime.liveSessions.map { $0.agent.rawValue + "|" + $0.sessionId })
        for (id, source) in unindexedWorkNoteSources where source.observedAt < cutoff && !live.contains(id)
            && (sessions.record(id: id)?.endedAt ?? .distantPast) < cutoff {
            unindexedWorkNoteSources[id] = nil
            pendingWorkNoteSources[id] = nil
        }
        recentWorkNotesPending = true
        queueWorkNoteRefresh(Array(unindexedWorkNoteSources.values))
    }

    private func queueWorkNoteRefresh(_ sources: [SessionIndexer.WorkNoteSource]) {
        for source in sources {
            pendingWorkNoteSources[source.id] = source
            unindexedWorkNoteSources[source.id] = source
        }
        guard workNoteRefreshTask == nil, !pendingWorkNoteSources.isEmpty || recentWorkNotesPending else { return }
        let token = UUID(); workNoteRefreshToken = token
        workNoteRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer { if workNoteRefreshToken == token { workNoteRefreshTask = nil } }
            var retries: [String: (observedAt: Date, count: Int)] = [:]
            while !Task.isCancelled, ownsNoteWriter, notesEnabledForQuit,
                  !pendingWorkNoteSources.isEmpty || recentWorkNotesPending {
                let recent = recentWorkNotesPending
                recentWorkNotesPending = false
                // Discovery gets its own bounded pass; failed old sources cannot fill its slots.
                let requested = recent ? [] : Array(pendingWorkNoteSources.values.sorted { $0.id < $1.id }.prefix(64))
                for source in requested { pendingWorkNoteSources[source.id] = nil }
                let retrying = Set(requested.filter { source in
                    retries[source.id].map { $0.observedAt == source.observedAt && $0.count > 0 } ?? false
                }.map(\.id))
                let refreshStarted = Date()
                let pass = await sessionIndexer.refreshWorkNotes(requested, previous: sessions, includeRecent: recent,
                                                                retrying: retrying)
                guard !Task.isCancelled else { return }
                let published: Bool
                if let pass { published = await publishWorkNotePass(pass) }
                else { published = false }
                guard !Task.isCancelled else { return }
                let refreshed = published ? (pass?.refreshedWorkNoteIDs ?? []) : []
                let unpublished = published ? [] : (pass?.refreshedWorkNoteIDs ?? []).compactMap { id -> SessionIndexer.WorkNoteSource? in
                    guard let record = pass?.index.record(id: id) else { return nil }
                    return requested.first { $0.id == id } ?? .init(agent: record.agent, sessionID: record.sessionId,
                        path: record.transcriptPath, observedAt: refreshStarted)
                }
                let failed = requested + (pass?.retryWorkNoteSources ?? []) + unpublished
                for source in (pass?.retryWorkNoteSources ?? []) + unpublished {
                    if (unindexedWorkNoteSources[source.id]?.observedAt ?? .distantPast) <= source.observedAt {
                        unindexedWorkNoteSources[source.id] = source
                    }
                }
                // A final transcript append or a concurrent scan can race the first read. Two
                // coalesced retries fit inside the writer's quiet period; persistent failure
                // remains suppressed and is retried on the existing two-minute cadence.
                var retry = false
                for source in Dictionary(failed.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new }).values where !refreshed.contains(source.id) {
                    // A newer end may arrive while this read/publication suspends. Keep that
                    // observation and give it its own flush retry, even in a long-running queue.
                    if let pending = pendingWorkNoteSources[source.id], pending.observedAt > source.observedAt { continue }
                    let count = retries[source.id].flatMap { $0.observedAt == source.observedAt ? $0.count : nil } ?? 0
                    guard count < 2 else { continue }
                    retries[source.id] = (source.observedAt, count + 1)
                    pendingWorkNoteSources[source.id] = source
                    retry = true
                }
                for id in refreshed where pendingWorkNoteSources[id] == nil {
                    unindexedWorkNoteSources[id] = nil
                    retries[id] = nil
                }
                if !refreshed.isEmpty {
                    await WorkNoteRunner.shared.run(workNoteInput(), client: projectMemoryClient, trigger: .turnEnd,
                        onlySessions: refreshed,
                        onChange: { [weak self] in if let self { await self.memoryDidSync() } })
                }
                if retry { do { try await Task.sleep(for: .seconds(2)) } catch { return } }
            }
        }
    }

    /// Posts what `LiveNotifier` decided, without holding the sampler: the first notice on a Mac macOS has never
    /// been asked about raises the permission prompt, and waiting for that answer inside a sample would freeze
    /// Live Runtime behind an alert — the mistake `notifyQuotaWithoutWaiting` records.
    ///
    /// Nothing is posted before the welcome has been answered, from a scripted run, or from the test host
    /// through the real notification center: a suite must not put a banner on the Mac that runs it.
    private func notifyLiveWithoutWaiting(_ notices: [LiveNotice], decidedAt: Date) {
        guard preferences.firstLaunchDone, !Snapshotter.isScripted,
              !(HerdwayApp.isHostingTests && noticeDelivery is SystemNoticeDelivery) else { return }
        Task { [weak self] in
            guard let self else { return }
            let asked = Date()
            let allowed = await self.noticeDelivery.requestAuthorization()
            self.noticeAuthorization = await self.noticeDelivery.authorization()
            // The first notice on a Mac that has never been asked waits behind macOS's own question, for as long
            // as that sits unanswered. What was news then is not news an hour later.
            guard allowed, !self.privacyMode, Date().timeIntervalSince(asked) < Self.liveNoticeShelfLife else { return }
            for notice in notices {
                // The switch can be turned off while macOS is still asking — and the wait can be answered.
                let settings = self.preferences.liveNoticeSettings
                guard notice.kind == .waiting ? settings.waiting : settings.finished else { continue }
                // The same wait, not merely a wait: one answered and followed by another has a notice of its own.
                if notice.kind == .waiting, self.liveWatch.entries[notice.sessionID]?.waitNoticeID != notice.id { continue }
                let accepted = await self.noticeDelivery.post(notice)
                // Posting suspends too: an answered wait may already have withdrawn its notice while macOS
                // was still accepting this request. Withdraw again after acceptance so it cannot reappear.
                let current = self.preferences.liveNoticeSettings
                let enabled = notice.kind == .waiting ? current.waiting : current.finished
                let stillWaiting = notice.kind != .waiting
                    || self.liveWatch.entries[notice.sessionID]?.waitNoticeID == notice.id
                if accepted && (!enabled || !stillWaiting) {
                    await self.noticeDelivery.withdraw([notice.id])
                }
            }
        }
    }

    /// How long a decided notice may wait for macOS's permission question to be answered and still be posted.
    static let liveNoticeShelfLife: TimeInterval = 60

    /// Whether to say that this build is new, asked once as the app starts. Never in a scripted run, whose captures
    /// must not depend on what an earlier run happened to leave in the preferences.
    func decideWhatsNew() {
        whatsNewDue = !Snapshotter.isScripted
            && WhatsNew.isDue(seen: preferences.whatsNewSeen, openedBefore: preferences.firstLaunchDone)
    }

    /// The list has been opened: this copy has seen this edition.
    func markWhatsNewSeen() {
        if preferences.whatsNewSeen < WhatsNew.edition { preferences.whatsNewSeen = WhatsNew.edition }
        if whatsNewDue { whatsNewDue = false }
    }

    /// Brings the app that hosts `session` forward. False when it has none Herdway can name — a session under
    /// tmux or over ssh — or the app has gone.
    ///
    /// The app above a process is looked up once and kept, and can change under it: a terminal that restarts and
    /// restores its sessions is a new app with a new pid over the same shells. So an app that has gone is looked
    /// for again before the button is allowed to do nothing.
    @discardableResult
    func jump(to session: LiveSession) -> Bool {
        guard let host = session.hostApp else { return false }
        if hostActivator(host) { return true }
        guard let pid = session.pid else { return false }
        let again = hostResolver(pid)
        hostCache[pid] = again
        guard let again, again != host else { return false }
        return hostActivator(again)
    }

    /// A click on a live-session notice: that session's app to the front, or — when it has none, or the session
    /// has ended since — Herdway's Live Runtime, which says what is running now.
    func openFromLiveNotice(_ watchKey: String) {
        guard !privacyMode else { return }
        if let session = runtime.liveSessions.first(where: { $0.watchKey == watchKey }), jump(to: session) { return }
        navigate(to: .runtime)
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: NSWorkspace.OpenConfiguration())
    }

    /// The quota alone, every two minutes, so the menu bar and the notices follow the agents' own writes
    /// without waiting for a scan.
    ///
    /// Claude Code's reading is in `~/.claude.json`, which the watcher follows, so a full scan already runs
    /// within seconds of every write there. Codex's is in the rollouts, which the watcher ignores on purpose —
    /// a running session writes one every turn, and rescanning on each would be the idle cost round 5
    /// removed. This reads the two caches and the newest rollout tails, which costs about a tenth of a second
    /// here, and applies the reading only when one of its numbers moved.
    func startQuotaPolling(every interval: TimeInterval = 120) {
        quotaPollTask?.cancel()
        quotaPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard let self, !Task.isCancelled else { return }
                await self.pollQuota()
                self.queueRecentWorkNoteRefresh()
            }
        }
    }

    /// One quota read, applied if it differs from the reading on screen. Skipped while a scan is running,
    /// which reads the same files itself.
    func pollQuota() async {
        guard !isRefreshing, !Task.isCancelled else { return }
        let generation = scanGeneration, revision = localQuotaRevision
        let sessions = self.sessions
        let quotaCache = codexQuotaCache
        let fresh = await quotaPollReader(sessions, quotaCache)
        // Only a refresh or another local reading supersedes this poll. An intervening account check
        // owns separate windows and must be merged with the poll even when it finishes first.
        guard !Task.isCancelled, !isRefreshing, generation == scanGeneration, revision == localQuotaRevision else { return }
        let previousLocal = quota.windows.filter { $0.agent != .antigravity }
        guard Set(fresh.windows) != Set(previousLocal) || fresh.expiredWindows != quota.expiredWindows else {
            // A rejected system request is still due even if the agent has not changed its cached number.
            notifyQuotaWithoutWaiting(withLastAntigravityCheck(fresh))
            return
        }
        await applyQuota(fresh)
    }

    /// The watcher is always installed and the preference is read when an event arrives, not when it is
    /// created: gating installation on the setting meant turning it off left the existing watcher rescanning,
    /// and turning it on did nothing until the next launch.
    private func installWatcher() async {
        // Resolving agent homes can wait for the login shell; constructing the watcher walks symlinked
        // capability folders. Neither belongs on main, even though subsequent FSEvents delivery is async.
        let current = watcher
        let memoryClient = projectMemoryClient
        watcher = await Task.detached(priority: .utility) { [weak self] in
            var dirs = AgentKind.allCases.map(\.homeDirectory)
            dirs.append(FS.home.appending(path: ".agents"))
            let claudeStateFile = ClaudeConfig.defaultStateFile
            dirs.append(claudeStateFile)
            dirs.append(AntigravityLayout.geminiFolder.appending(path: "GEMINI.md"))
            dirs.append(AgentKind.antigravity.homeDirectory.appending(path: "config.json"))
            let followed = (try? await memoryClient.followingProjects().flatMap { $0.claudeFollow?.folders ?? [] }) ?? []
            dirs += followed.map { URL(fileURLWithPath: $0) }
            // Asked again after every scan, for the followed note folders. The same answer keeps the same watcher.
            if let current, current.covers(paths: dirs.map(\.path), contentDirectories: followed) { return current }
            return DirectoryWatcher(paths: dirs.map(\.path), contentDirectories: followed,
                                    claudeStateFile: claudeStateFile, onBurst: { [weak self] change in
                Task { @MainActor in
                    await self?.watchedFilesChanged(change)
                }
            })
        }.value
    }

    private func watchedFilesChanged(_ change: DirectoryWatcher.Change) async {
        guard preferences.autoRefreshOnFileChange else { return }
        // Only bursts containing the state file need its fingerprint; other measured bookkeeping
        // has no inventory fields. A real settings/skill edit still bypasses the deadline.
        let fingerprint = change.containsClaudeStateFile ? await Task.detached(priority: .utility) {
            ClaudeConfig.inventoryFingerprint(at: ClaudeConfig.defaultStateFile)
        }.value : nil
        guard preferences.autoRefreshOnFileChange else { return }
        if let deadline = claudeStateRefresh.deadline(reason: .fileChange,
                onlyBookkeepingFiles: change.onlyBookkeepingFiles, containsClaudeStateFile: change.containsClaudeStateFile,
                fingerprint: fingerprint, now: Date()) {
            if deferredClaudeChange == nil { deferredClaudeChange = change } else { deferredClaudeChange?.merge(change) }
            guard claudeStateRefreshTask == nil else { return }
            claudeStateRefreshTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
                catch { return }
                guard let self else { return }
                let pending = self.deferredClaudeChange
                self.claudeStateRefreshTask = nil
                self.deferredClaudeChange = nil
                if let pending { await self.watchedFilesChanged(pending) }
            }
            return
        }
        let bookkeepingOnly = claudeStateRefresh.shouldSkipSessionPass(
            reason: .fileChange,
            onlyBookkeepingFiles: change.onlyBookkeepingFiles,
            containsClaudeStateFile: change.containsClaudeStateFile,
            fingerprint: fingerprint
        )
        await refreshAll(reason: .fileChange, triggerNames: change.triggerNames, skipSessionPass: bookkeepingOnly)
    }

    func memoryDidSync() { memoryRevision += 1 }
    func refreshPickupSources(
        compute: @escaping @Sendable ([SessionRecord], [String: SessionMemoryScope], MemoryLabels) async -> [String: SessionRecord] = { records, scopes, labels in
            await Task.detached(priority: .utility) { MemoryPickups.sources(records, scopes: scopes, labels: labels) }.value
        }
    ) async {
        while !Task.isCancelled {
            let version = sessionState.version
            let records = sessions.sessions
            let scopes = memoryScopes, labels = memoryLabels
            let pickups = await compute(records, scopes, labels)
            guard !Task.isCancelled else { return }
            guard version == sessionState.version, scopes == memoryScopes, labels.excluded == memoryLabels.excluded else { continue }
            if sessionState.snapshot.presentation.pickupSources != pickups {
                var snapshot = sessionState.snapshot
                snapshot.presentation.pickupSources = pickups
                sessionState.snapshot = snapshot
            }
            return
        }
    }
    func refreshFollowups(now: Date = Date()) async {
        followupGeneration += 1
        let generation = followupGeneration, version = sessionState.version, records = sessions.sessions, scopes = memoryScopes, labels = memoryLabels
        let live = runtime.liveSessions, reviews = reviews, seconds = Double(preferences.liveFinishedMinutes) * 60
        let rows = await Task.detached(priority: .utility) {
            NotFollowedUp.select(records, scopes: scopes, labels: labels, live: live, reviews: reviews, minimumSeconds: seconds, now: now)
        }.value
        guard generation == followupGeneration, version == sessionState.version else { return }
        let chipMatches = Set(rows.map(\.id))
        if sessionState.snapshot.presentation.notFollowedUp != rows
            || sessionState.snapshot.presentation.facts.chipMatches[.notFollowedUp] != chipMatches {
            var snapshot = sessionState.snapshot
            snapshot.presentation.notFollowedUp = rows
            snapshot.presentation.facts.chipMatches[.notFollowedUp] = chipMatches
            sessionState.snapshot = snapshot
        }
        followupUpdatedAt = now
    }
    func dismissFollowup(_ session: SessionRecord) async {
        reviews[NotFollowedUp.key(session)] = FindingReview(severity: .info, reviewedAt: Date())
        await reviewStore.save(reviews)
        await refreshFollowups()
    }

    func memoryLabelsChanged() async {
        continueLocations.invalidateAll()
        if let labels = try? await MemoryLabelsStore.shared.load() { memoryLabels = labels }
        await publishSessionIndex(sessions)
        memoryRevision += 1
    }

    // MARK: Derived

    var lastRefreshDescription: String {
        guard let lastRefresh else { return HerdwayL10n.string("not scanned yet") }
        if Date().timeIntervalSince(lastRefresh) < 5 { return HerdwayL10n.string("just updated") }
        return HerdwayL10n.format("updated %@", Format.relative(lastRefresh))
    }

    /// The three counts every surface uses — sidebar, Overview, menu bar, the sidebar pulse and the Doctor's header — so
    /// none of them can count the same list its own way. See `FindingBucket`.
    var findingCounts: [FindingBucket: Int] { FindingReviews.counts(findings, reviews: reviews) }

    /// The number on the Doctor's badge: unreviewed high-priority findings. It used to count everything at
    /// medium or higher, and nothing but editing files could lower it; reviewing a finding now does.
    var needsYouCount: Int { findingCounts[.needsYou] ?? 0 }

    /// "2 need you · 24 when you have time · 16 for awareness", leaving out any bucket that is empty.
    var findingSummary: String {
        let counts = findingCounts
        let parts = FindingBucket.allCases.compactMap { b in (counts[b] ?? 0) > 0 ? b.phrase(counts[b] ?? 0) : nil }
        return parts.isEmpty ? HerdwayL10n.string("Nothing to report") : parts.joined(separator: " · ")
    }

    /// Findings someone has marked reviewed whose review still holds, highest first.
    var reviewedFindings: [DoctorFinding] {
        DoctorTriage.ranked(findings.filter { FindingBucket.of($0) != .forAwareness && FindingReviews.isReviewed($0, in: reviews) })
    }

    /// The first things worth doing, at most three. See `DoctorTriage.nextUp`.
    var nextUp: [DoctorFinding] { DoctorTriage.nextUp(findings, reviews: reviews) }

    func isReviewed(_ finding: DoctorFinding) -> Bool { FindingReviews.isReviewed(finding, in: reviews) }

    /// Marks findings reviewed at the severity they have now. Nothing on disk changes; they stop counting until
    /// their evidence changes.
    func markReviewed(_ items: [DoctorFinding], at now: Date = Date()) async {
        guard !items.isEmpty else { return }
        let hadNextUp = !nextUp.isEmpty
        for f in items { reviews[f.id] = FindingReview(f, at: now) }
        if hadNextUp && nextUp.isEmpty { tidyMoments += 1 }
        await reviewStore.save(reviews)
        await refreshFollowups()
    }

    /// Takes a review back, so the finding counts again.
    func restoreReview(_ items: [DoctorFinding]) async {
        let before = reviews.count
        for f in items { reviews.removeValue(forKey: f.id) }
        if reviews.count != before {
            await reviewStore.save(reviews)
            await refreshFollowups()
        }
    }

    /// Findings as the Doctor just produced them, with the reviews that still hold.
    ///
    /// Every diagnosis goes through here — the end of a scan, the end of a bench, both sides of a process stop —
    /// so a review cannot outlive its evidence on one path and not another. A review whose finding vanished is
    /// forgotten only when this pass read what that finding came from (`FindingReviews.wasRead`), the per-path and
    /// per-agent rule `FixVerification` holds a "fixed" claim to.
    ///
    /// `scanStartedAt` is set by the scan itself. A diagnosis that lands while a scan is running — a bench, a
    /// process stop — reads a read record `beginScan` has just cleared, so it leaves the reviews alone; and the
    /// "All tidy" moment is judged only by a pass that began after the person acted, so a scan already under way
    /// when a fix was applied does not spend it.
    func publish(_ fresh: [DoctorFinding], scanStartedAt: Date? = nil) async {
        let hadNextUp = !nextUp.isEmpty
        if findings != fresh { findings = fresh }
        let isOwnPass = scanStartedAt != nil || !isRefreshing
        if isOwnPass {
            // Review reconciliation only needs read coverage. Resolving every saved MCP check here can walk
            // hundreds of project contexts on the main actor, even when no review refers to a server.
            let source = metricSource()
            let kept = FindingReviews.reconciled(reviews, with: fresh, unreadablePaths: source.unreadablePaths,
                                                 incompleteAgents: source.incompleteSessionAgents)
            if kept != reviews {
                reviews = kept
                await reviewStore.save(kept)
            }
        }
        if let acted = personActedAt, isOwnPass, scanStartedAt.map({ acted <= $0 }) ?? true {
            personActedAt = nil
            if hadNextUp && nextUp.isEmpty { tidyMoments += 1 }
        }
    }

    /// Registers a change on the window's undo stack under its own name ("Undo Disable terraform server").
    ///
    /// Only for changes whose recovery is a backup Herdway restores: a Trash move is put back from Finder and a
    /// stopped process does not come back, so neither is offered to ⌘Z. There is no Redo — the restore is
    /// asynchronous and is itself recorded, and undoable, in the ledger.
    private func registerUndo(recordID: String, fix: FixAction) {
        guard let manager = undoManager, case .undo = FixPlanner.recovery(for: fix.kind) else { return }
        let token = UndoToken(recordID: recordID)
        undoTokens[recordID] = token
        manager.registerUndo(withTarget: token) { [weak self] token in
            let id = token.recordID
            Task { @MainActor in await self?.undoFromMenu(recordID: id) }
        }
        manager.setActionName(fix.label)
    }

    func registerUndoForTesting(recordID: String, fix: FixAction) { registerUndo(recordID: recordID, fix: fix) }
    func forgetUndoForTesting(recordID: String) {
        if let token = undoTokens.removeValue(forKey: recordID) { undoManager?.removeAllActions(withTarget: token) }
    }

    /// Edit ▸ Undo for a change: the same restore, and the same conflict refusal, as the card's own button.
    func undoFromMenu(recordID: String) async {
        undoTokens[recordID] = nil
        guard let record = fixRecords.first(where: { $0.id == recordID }), !record.isUndone else { return }
        await undo(record)
    }

    func sidebarBadge(for section: SidebarSection) -> Int? {
        switch section {
        // The projects whose folder is still on disk: what the list shows until "Hide missing" is turned off. It
        // counted every folder any agent ever recorded — 394 on this Mac, 253 of them deleted test and scratch
        // folders — beside a list of 141.
        case .projects: return inventory.projects.filter(\.exists).count
        case .sessions: return sessions.sessions.filter { !$0.isChild }.count
        case .runtime: return liveSessionCount
        case .doctor: return needsYouCount
        // Not a sum of the six. Skills plus hooks plus plugins is a number nobody could defend, and this
        // round exists to remove those; each tab carries its own count in the picker instead.
        case .overview, .inventory, .agents: return nil
        }
    }

    /// The six numbers that used to be sidebar badges, unchanged, now shown on the Inventory picker.
    func inventoryCount(_ tab: InventoryTab) -> Int {
        switch tab {
        case .skills: inventory.skills.count
        case .subagents: inventory.subagents.count
        case .mcp: inventory.mcpServers.count
        case .rules: inventory.instructionFiles.count + inventory.commands.count
        case .hooks: inventory.hooks.count
        case .plugins: inventory.plugins.count
        }
    }

    /// Settings whose configured value and measured behaviour disagree. It was the Switches sidebar badge.
    var switchDisagreementCount: Int { switches.filter { $0.agreement == .disagrees }.count }

    func forecast(agent: AgentKind, project: String) -> ContextForecast? { forecasts[ContextForecast.key(agent: agent, projectPath: project)] }

    // MARK: MCP bench

    /// The resolver is injectable so fixtures can suspend it while a scan or an opt-out arrives.
    var benchCandidatesBuilder: @Sendable (Inventory, CapabilityContext) -> [MCPServerRecord] = { inventory, context in
        context == .all ? CapabilityResolver.benchCandidates(in: inventory)
            : inventory.mcp(context: context).filter { $0.state.isAvailable }.map(\.server)
    }

    /// Candidate resolution walks project configurations. Do it away from the UI and retry if the
    /// inventory changed during the walk; a stale result must never start a now-disabled server.
    private func resolvedBenchCandidates(context: CapabilityContext) async -> [MCPServerRecord]? {
        while !Task.isCancelled {
            let snapshot = inventory, revision = inventoryRevision, build = benchCandidatesBuilder
            let worker = Task.detached(priority: .userInitiated) { build(snapshot, context) }
            let candidates = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return nil }
            if revision == inventoryRevision { return candidates }
        }
        return nil
    }

    func bench(_ server: MCPServerRecord, approval: MCPCheckApproval? = nil) async {
        guard !server.requiresCheckApproval || approval != nil else { return }
        await bench([server], automatic: false, approval: approval)
    }

    func benchAll(context: CapabilityContext = .all) async {
        guard let candidates = await resolvedBenchCandidates(context: context) else { return }
        await bench(candidates)
    }

    func bench(_ servers: [MCPServerRecord]) async {
        let eligible = servers.filter { !$0.requiresCheckApproval }
        let skipped = servers.count - eligible.count
        if skipped > 0 {
            noticeRecordID = nil
            actionNotice = "Skipped \(Format.count(skipped, "server")) requiring review. Select each server in MCP to check it individually."
        }
        await bench(eligible, automatic: false)
    }

    /// Policy refusals are neither measurements nor a reason to retry in the same automatic pass.
    @discardableResult
    private func bench(_ servers: [MCPServerRecord], automatic: Bool, approval: MCPCheckApproval? = nil) async -> Set<String> {
        // One bench at a time: the automatic run after a scan and the "Bench all" button both reach here, and two
        // concurrent runs spawned every server twice, fought over `refreshStatus`, and the first to finish
        // cleared `isBenching` while the second was still running.
        guard !servers.isEmpty, !isBenching else { return [] }
        isBenching = true
        var refused = Set<String>()
        var measured = false
        let revision = inventoryRevision
        for (i, s) in servers.enumerated() {
            guard !Task.isCancelled else { break }
            if automatic {
                // Each check yields to Settings and scans. Revalidate the remaining queue before starting
                // another process: an opt-out, disabled definition or changed command invalidates that request.
                guard Self.mayBenchOnItsOwn(preferences) else { break }
                if isRefreshing { autoBenchDue = true; break }
                guard let current = await resolvedBenchCandidates(context: .all) else { break }
                guard Self.mayBenchOnItsOwn(preferences) else { break }
                if isRefreshing { autoBenchDue = true; break }
                guard current.contains(where: {
                    $0.id == s.id && MCPBench.configFingerprint($0) == MCPBench.configFingerprint(s)
                        && Self.benchIsDue($0, result: benchResults[$0.id])
                }) else { continue }
            } else if s.isProjectDefinition || approval != nil {
                // A scan can revoke trust or replace a definition while the previous server runs.
                guard !isRefreshing, revision == inventoryRevision else {
                    noticeRecordID = nil
                    actionNotice = "Project configuration changed. Review it and run the check again."
                    continue
                }
            }
            refreshStatus = servers.count == 1 ? "Benchmarking \(s.name)…" : "Benchmarking \(s.name) (\(i + 1)/\(servers.count))…"
            let result = await benchRunner(s, preferences.mcpBenchTimeoutSeconds, approval)
            // A run that failed because its task was cancelled measured the cancellation, not the server. Kept, it
            // read as a server that fails to start, and a failed result is not re-benched for a day (`benchIsDue`).
            if Task.isCancelled { break }
            if result.failedStage == .policy {
                refused.insert(s.id)
                if !automatic {
                    noticeRecordID = nil
                    actionNotice = result.error
                }
                continue
            }
            benchResults[s.id] = result
            measured = true
        }
        if measured {
            await benchStore.save(benchResults)
            // Forecast and diagnose once for the whole run, not once per server.
            await recomputeAfterBench()
        }
        if !isRefreshing { refreshStatus = "" }
        isBenching = false
        // An automatic check this run turned away (`autoBenchIfNeeded`): made now, with the run's results saved.
        if autoBenchDue {
            autoBenchDue = false
            await autoBenchIfNeeded()
        }
        return refused
    }

    /// A bench and a scan run side by side: a file change starts a scan while the automatic bench is still going.
    /// Both publish forecasts, latency and switches, and neither knew which was newer — a scan that captured the bench
    /// results just before a bench saved new ones published forecasts without them, and a recompute that captured the
    /// inventory before a scan published over that scan's newer forecasts. The scan that is running, or the one that
    /// overtook this recompute, is asked to recompute once it ends.
    func recomputeAfterBench() async {
        if isRefreshing { benchChangedDuringScan = true; return }
        let generation = scanGeneration
        let indexRevision = sessionIndexRevision
        let benchSnapshot = benchResults
        func overtaken() -> Bool {
            guard generation != scanGeneration || indexRevision != sessionIndexRevision || benchSnapshot != benchResults || isRefreshing else { return false }
            benchChangedDuringScan = true
            return true
        }
        // Off the main actor, for the reason `run(_:_:_:)` exists: the forecast walks every project and reads
        // their instruction files, and `latencyBreakdowns` re-parses `~/.claude.json` (162 KB here). Doing
        // both here on the main actor froze the window for as long as they took, and the automatic bench
        // after every launch and every file-change scan reaches this line.
        let (inv, idx, bench, window) = (inventory, sessions, benchResults, preferences.claudeContextWindow)
        let memoryContext = (try? await projectMemoryClient.contextCosts(paths: inv.projects.map(\.path), knownScopes: memoryScopes)) ?? [:]
        let recomputed = await Task.detached(priority: .userInitiated) { () -> ([String: ContextForecast], [String: LatencyBreakdown]) in
            let forecasts = ContextForecaster.forecastAll(inventory: inv, sessions: idx, bench: bench, claudeWindow: window, projectMemory: memoryContext)
            return (forecasts, Self.latencyBreakdowns(inventory: inv, bench: bench))
        }.value
        if overtaken() { return await recomputeIfScanEnded() }
        forecasts = recomputed.0
        latency = recomputed.1
        // A bench result is the effective side of the MCP start-up switches, so the list is rebuilt with it.
        let fc = forecasts
        let refreshedSwitches = await Task.detached { SwitchInventory.build(inventory: inv, sessions: idx, bench: bench, forecasts: fc,
                                                                            claude: ClaudeConfig(), codex: CodexConfig(),
                                                                            environment: LoginEnvironment.shared.environment) }.value
        if overtaken() { return await recomputeIfScanEnded() }
        switches = refreshedSwitches
        let freshFindings = await diagnoseNow()
        if overtaken() { return await recomputeIfScanEnded() }
        await publish(freshFindings)
        if overtaken() { return await recomputeIfScanEnded() }
        // A benched cold start is half of what the verdict calls setup overhead, and the forecast it just
        // recomputed is the other input to the tokens sentence.
        rebuildVerdict()
        await rebuildOutcomes()
    }

    /// A scan overtook a recompute and has already ended, so nothing is left to pick the flag up: do it here.
    private func recomputeIfScanEnded() async {
        guard !isRefreshing, benchChangedDuringScan else { return }
        benchChangedDuringScan = false
        await recomputeAfterBench()
    }

    // MARK: Fix actions

    /// A write that queues behind a running scan must verify against the subsequent scan, not its old snapshot.
    func refreshForCapabilityChange() async {
        await refreshAll(reason: .manual)
        if refreshLoopIsRunning {
            await withCheckedContinuation { capabilityRefreshWaiters.append($0) }
        }
    }

    /// Applies a fix, records what it wrote and what the number was before it ran, and re-measures after.
    ///
    /// `finding` is what tells the fix which number it is about — a fix on its own knows the file it writes,
    /// not the forecast or the server the finding was reporting. It is optional so the four screens that
    /// apply a fix without a finding to hand keep working; those record the write with no delta line.
    /// The change waiting for the user's yes: every action that changes local state goes through this sheet
    /// (`ChangePreviewSheet`), whether it came from a Doctor card or an enable/disable button in Inventory.
    @Published var pendingChange: FixPlan?
    /// Why the sheet is showing a second preview — the file moved on between preview and apply.
    @Published var previewNotice: String?

    /// Which `propose` the sheet is waiting for: the latest one.
    ///
    /// Each proposal is planned off the main actor, so they finish in the order their plans take rather than
    /// the order they were clicked in — a Trash plan sizes every folder it names, a settings toggle reads one
    /// small file. Whichever finished last took the sheet: click "Move to Trash", then "Disable" while the first
    /// is still being planned, and the Trash plan replaced the Disable sheet under the pointer once it landed.
    private var proposal = 0
    /// What `propose` plans with. A property rather than a direct call only so a test can decide which of two
    /// plans finishes first; the app never replaces it.
    var planner: @Sendable (FixAction, DoctorFinding?) throws -> FixPlan = { try FixPlanner.plan($0, finding: $1) }

    /// Computes what `fix` would do and shows it. Nothing is written until `apply(_:finding:plan:)` runs with
    /// the plan the sheet shows. Actions that change nothing — reveal, open, copy — skip the sheet.
    func propose(_ fix: FixAction, finding: DoctorFinding? = nil) {
        guard fix.kind.changesLocalState else { Task { await apply(fix, finding: finding) }; return }
        lastError = nil
        previewNotice = nil
        proposal &+= 1
        let this = proposal, plan = planner, snapshot = inventory, context = capabilityContext
        Task {
            do {
                let planned = try await Task.detached(priority: .userInitiated) {
                    try FixPlanner.withCapability(plan(fix, finding), inventory: snapshot, context: context)
                }.value
                guard this == proposal else { return }
                pendingChange = planned
            } catch {
                guard this == proposal else { return }
                lastError = "\(fix.label): \(error.localizedDescription)"
            }
        }
    }

    /// Applies `shown` — the plan the sheet drew — and nothing else. A stale plan is not applied; the sheet stays
    /// open with a fresh preview.
    ///
    /// It used to apply whatever `pendingChange` held by the time the button's task ran, which is not always
    /// the plan on screen: a proposal that finished late could put another fix's plan there while its sheet
    /// was being swapped in.
    func applyPendingChange(_ shown: FixPlan) async {
        guard pendingChange?.id == shown.id else { return }
        // The notice describes the attempt before this one. Left set, a success after a refusal took the early
        // return below, so the sheet stayed open over a write that had happened, still saying nothing was
        // written — and a third press was refused as stale by that write.
        previewNotice = nil
        await apply(shown.fix, finding: shown.finding, plan: shown)
        if let notice = previewNotice, notice.contains("changed after the preview") { return }
        if pendingChange?.id == shown.id { pendingChange = nil }
    }

    func apply(_ fix: FixAction, finding: DoctorFinding? = nil, plan: FixPlan? = nil) async {
        lastError = nil
        actionNotice = nil
        noticeRecordID = nil
        let metrics = FixMetric.forFix(fix, finding: finding)
        let before: [FixValue?]
        if metrics.isEmpty {
            before = []
        } else {
            // Off the main actor, as `rebuildOutcomes` samples `after`: "On disk" for a folder walks the folder.
            // Sampling a before-value does not verify whether an MCP result is current. The after-value
            // and its verification resolve that evidence separately, off the main actor.
            let source = metricSource()
            before = await Task.detached(priority: .userInitiated) { metrics.map { $0.sample(from: source) } }.value
        }
        // What the sessions this change touches started with until now, taken before it writes anything (T75), and
        // which of them are running right now — those started with what was there before.
        let startup = StartupWatch.build(for: fix.kind, sessions: sessions.sessions,
                                         running: runtime.liveSessions.map(\.sessionId))
        // For an allow rule (T93), the prompts answered per session before it, taken the same way.
        let prompts = PromptWatch.build(for: fix.kind, sessions: sessions.sessions,
                                        running: runtime.liveSessions.map(\.sessionId))
        // The hours of any session whose transcript this change moves to the Trash (`LocalActivity`).
        let trashed: [String]
        switch fix.kind {
        case .trash(let path): trashed = [path]
        case .trashMany(let paths): trashed = paths
        default: trashed = []
        }
        let removedSpans = RemovedSessionSpan.of(sessions.sessions, under: trashed)
        let removed: [RemovedSessionSpan]? = removedSpans.isEmpty ? nil : removedSpans
        var recorded: String?
        func record(_ writes: [FileWrite], label: String, finished: Bool = true) async {
            guard !writes.isEmpty || !metrics.isEmpty else { return }
            // A change that did not finish may not have changed what loads, so no session is asked to confirm it.
            var entry = FixRecord.applied(fix, label: label, finding: finding, writes: writes,
                                          metrics: metrics, before: before, finished: finished,
                                          startup: finished && !writes.isEmpty ? startup : nil,
                                          removedSessions: writes.isEmpty ? nil : removed,
                                          prompts: finished && !writes.isEmpty ? prompts : nil)
            entry.agent = entry.agent ?? plan?.capabilityChange?.agent
            fixRecords = await ledger.append(entry)
            if !writes.isEmpty { recorded = entry.id }
        }
        do {
            let writes = try await FixExecutor.apply(fix, model: self, plan: plan)
            await record(writes, label: fix.label)
            if fix.kind.changesLocalState { personActedAt = Date() }
            if let recorded { registerUndo(recordID: recorded, fix: fix) }
            switch fix.kind {
            case .terminateProcess, .terminateProcesses:
                // Give the process a moment to exit, then re-sample and re-diagnose without a full rescan.
                try? await Task.sleep(for: .milliseconds(700))
                await sampleRuntime(force: true)
                await publish(await diagnoseNow())
                actionNotice = "Process update complete"
            case .copyCommand:
                actionNotice = "Command copied"
            case .reveal, .openInEditor, .openURL, .openSessions, .copyHandoffNote:
                // A copied note says so itself (`copyHandoffNote`), with its length.
                break
            default:
                await refreshForCapabilityChange()
                if let change = plan?.capabilityChange {
                    let snapshot = inventory, files = plan?.files ?? [], recordID = recorded
                    let receipt = await Task.detached(priority: .userInitiated) {
                        CapabilityChangeReceipt.verify(change, files: files, inventory: snapshot, recordID: recordID)
                    }.value
                    capabilityChangeReceipt = receipt
                    if let recorded, var entry = fixRecords.first(where: { $0.id == recorded }) {
                        entry.capabilityReceipt = receipt
                        fixRecords = await ledger.update(entry)
                    }
                    actionNotice = "\(receipt.result.rawValue) · \(change.agent.displayName) · \(change.scope.displayName)"
                } else {
                    actionNotice = "\(fix.label) saved; check the result in Doctor"
                }
                noticeRecordID = recorded
                HerdwayAccessibility.announce("\(fix.label) applied")
            }
            // Every branch, not only the ones that rescan: the process-termination branch re-diagnoses in
            // place and never reaches `runRefresh`, and a fix that shows a before and no after is the whole
            // feature missing.
            await rebuildOutcomes()
        } catch {
            // A fix that failed after writing something still gets a ledger row for what it did write, so the
            // change is nameable and undoable. The row says the fix did not finish.
            if let partial = error as? FixExecutor.PartialFailure, !partial.writes.isEmpty {
                await record(partial.writes, label: fix.label + " (did not finish)", finished: false)
            }
            // `ProcessTerminator` is built for partial success: it signals every pid it can and reports the
            // ones it could not at the end. Quitting eight orphans where one had already exited used to
            // signal seven and then skip the re-sample entirely, so the seven that did stop stayed listed.
            switch fix.kind {
            case .terminateProcess, .terminateProcesses:
                try? await Task.sleep(for: .milliseconds(700))
                await sampleRuntime(force: true)
                await publish(await diagnoseNow())
            default: break
            }
            await rebuildOutcomes()
            // A preview whose file moved on is not a failed fix: nothing was written. Re-plan and say so, so
            // the sheet shows what the file holds now instead of what it held when the button was pressed.
            if let partial = error as? FixExecutor.PartialFailure, partial.writes.isEmpty, partial.underlying is FixPlanner.Stale, plan != nil {
                previewNotice = error.localizedDescription
                do {
                    let snapshot = inventory, context = capabilityContext
                    pendingChange = try await Task.detached(priority: .userInitiated, operation: {
                        try FixPlanner.withCapability(FixPlanner.plan(fix, finding: finding), inventory: snapshot, context: context)
                    }).value
                } catch let replanError {
                    // The file no longer plans — it was overwritten with something that is not a JSON object or valid
                    // TOML. `try?` dropped that, and the sheet went on offering the old diff with Apply enabled under
                    // "Review the new preview", refusing the same way on every press. Say why instead, and close it.
                    pendingChange = nil
                    previewNotice = nil
                    lastError = "\(fix.label): \(replanError.localizedDescription)"
                }
                return
            }
            lastError = "\(fix.label) failed: \(error.localizedDescription)"
        }
    }

    // MARK: Misc

    func revealBackupsFolder() { NSWorkspace.shared.activateFileViewerSelecting([Backups.root]) }

    /// Opens Settings on the backups list through the scene's own action (`herdwaySettingsAccess`), or the
    /// responder-chain actions before a window has handed that action over.
    func openBackupsSettings() {
        settingsTab = .backups
        openSettingsWindow()
    }

    /// Opens Settings on its first tab, for the palette's "Open Settings".
    func openSettings(pane: GeneralPane = .workspace) {
        generalPane = pane
        settingsTab = .general
        openSettingsWindow()
    }

    private func openSettingsWindow() {
        if let settingsOpener {
            settingsOpener()
            return
        }
        for name in ["showSettingsWindow:", "showPreferencesWindow:"] {
            if NSApp.sendAction(Selector((name)), to: nil, from: nil) { return }
        }
    }

    // MARK: The fix ledger, the delta, and undo

    /// Everything a metric can be sampled from, taken from the values the sections themselves read. Nothing
    /// here recomputes a number: a second implementation of a figure already on screen is how two parts of
    /// Herdway come to disagree about it. Verification adds current MCP fingerprints off the main actor in
    /// `rebuildOutcomes`; they are not needed when sampling a value or reconciling reviews.
    func metricSource() -> FixMetric.Source {
        let failedAgents = Set(sessions.coverage.compactMap { agent, cov -> AgentKind? in
            cov.storeUnreadable || cov.storeWindowMismatch == true || cov.sourceListingIncomplete == true || cov.sourceReadIncomplete == true
                || cov.errors > 0 ? agent : nil
        })
        return FixMetric.Source(forecasts: forecasts, bench: benchResults, findings: findings,
                         // Orphans too: they are the processes a Quit acts on, and they are not in `processes`, which
                         // holds only what an agent started. Without them "Still running" was 0 before and 0 after,
                         // whether or not the process had obeyed the signal.
                         runningPIDs: Set(runtime.processes.map(\.pid)).union(runtime.orphans.map(\.pid)),
                         checkedAt: inventory.scannedAt, runtimeCheckedAt: runtime.orphansSampledAt,
                         unreadablePaths: GuardedIO.state.report().unreadablePaths,
                         incompleteSessionAgents: failedAgents)
    }

    /// Each rebuild takes a snapshot before suspending for file reads. A later rebuild or ledger update
    /// invalidates it, so an older scan cannot replace newer records, Undo buttons or measurements.
    private var outcomesGeneration = 0

    /// Re-measures every recorded fix against the current scan and works out what can still be undone.
    ///
    /// `before` is never re-sampled — it is frozen as the number the user was looking at when they pressed the
    /// button. `after` is refreshed every time, so a card restored from the ledger after a relaunch shows the
    /// state of the file now, not the state it had when the fix ran.
    func rebuildOutcomes() async {
        outcomesGeneration &+= 1
        let generation = outcomesGeneration
        let records = fixRecords
        guard !records.isEmpty else { outcomes = []; return }
        let snapshot = metricSource()
        let evidenceInventory = inventory
        let evidenceNow = Date()
        let needsBenchEvidence = records.contains { $0.metrics.contains { $0.kind == .mcpColdStart } }
        let indexed = sessions.sessions
        // Resolving MCP checks, file reads, and up to `visibleLimit` sha256 hashes are all off the main actor.
        // Keep the inventory and bench snapshot paired; a later rebuild's generation rejects an older result.
        let computed = await Task.detached(priority: .utility) { () -> ([FixRecord], [String: UndoState], FixMetric.Source) in
            var source = snapshot
            if needsBenchEvidence {
                source.currentBenchFingerprints = CapabilityResolver.currentBenchEvidence(in: evidenceInventory, bench: source.bench, now: evidenceNow)
                    .compactMapValues { $0.result.configFingerprint }
            }
            var refreshed: [FixRecord] = []
            var states: [String: UndoState] = [:]
            for var r in records {
                // The first session found is kept on the record and never looked for again: the index forgets
                // transcripts as they age, and a later session must not take its place.
                if var watch = r.startup, watch.confirmed == nil,
                   let found = StartupConfirmation.find(watch, appliedAt: r.appliedAt, undoneAt: r.undoneAt, sessions: indexed) {
                    watch.confirmed = found
                    r.startup = watch
                }
                // The sessions after an allow rule (T93), kept on the record the same way, their counts read again.
                if let watch = r.prompts {
                    r.prompts = watch.resolved(appliedAt: r.appliedAt, undoneAt: r.undoneAt, sessions: indexed)
                }
                r.after = r.metrics.map { metric in
                    if metric.kind == .mcpColdStart, let id = metric.serverID,
                       let b = source.bench[id],
                       (b.date < r.appliedAt || b.configFingerprint != source.currentBenchFingerprints[id]) {
                        return nil
                    }
                    return metric.sample(from: source)
                }
                if states.count < FixOutcome.visibleLimit { states[r.id] = UndoExecutor.state(for: r) }
                refreshed.append(r)
            }
            return (refreshed, states, source)
        }.value
        guard generation == outcomesGeneration else { return }
        let source = computed.2
        let merged = await ledger.updateAll(computed.0)
        guard generation == outcomesGeneration else { return }
        // Undo or another fix may have landed during those reads. Render the ledger's merged rows, and
        // recheck only the states whose writes or Undo progress changed since the snapshot was taken.
        let published = await Task.detached(priority: .utility) { () -> ([FixOutcome], [String: StartupFollowUp]) in
            let snapshots = Dictionary(computed.0.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var followUps: [String: StartupFollowUp] = [:]
            let outcomes = merged.enumerated().map { offset, r -> FixOutcome in
                let state: UndoState
                if offset >= FixOutcome.visibleLimit {
                    state = .unchecked
                } else if let snapshot = snapshots[r.id], snapshot.writes == r.writes,
                          snapshot.undoneAt == r.undoneAt, snapshot.undoneWriteCount == r.undoneWriteCount,
                          let checked = computed.1[r.id] {
                    state = checked
                } else {
                    state = UndoExecutor.state(for: r)
                }
                let lines = r.lineIndices.compactMap { i -> FixOutcome.Line? in
                    guard let before = r.before[i] else { return nil }
                    return FixOutcome.Line(label: r.metrics[i].label, before: before,
                                           after: r.after.indices.contains(i) ? r.after[i] : nil)
                }
                let startup = StartupFollowUp.make(r.startup, appliedAt: r.appliedAt, undoneAt: r.undoneAt, sessions: indexed)
                if let startup { followUps[r.id] = startup }
                return FixOutcome(id: r.id, recordID: r.id, findingID: r.findingID, findingTitle: r.findingTitle,
                                  fixLabel: r.fixLabel, appliedAt: r.appliedAt, lines: lines,
                                  note: nil, undo: state, check: FixVerification.check(r, source: source, undo: state),
                                  startup: startup, prompts: PromptFollowUp.make(r.prompts, undoneAt: r.undoneAt))
            }
            return (outcomes, followUps)
        }.value
        guard generation == outcomesGeneration else { return }
        fixRecords = merged
        outcomes = published.0
        // Only a change the person can see the result of is announced: one whose finding's card or "Just fixed" shows
        // it. A switch flipped in Inventory has no such card, and an announcement of a number shown nowhere is noise.
        noteConfirmations(published.1.filter { id, _ in merged.contains { $0.id == id && $0.findingID != nil } })
    }

    /// Announces a change's first measured session the once it arrives, and marks it when it started lighter than
    /// its project's usual spread (T75). The first pass of a process only learns what is already known, so a
    /// confirmation is never announced again at the next launch.
    private func noteConfirmations(_ followUps: [String: StartupFollowUp]) {
        // Nothing is learnt before an index exists: a pass that ran ahead of the cached index would learn an empty
        // set, and the next pass would announce every confirmation that was already there, at every launch.
        guard sessions.indexedAt != nil else { return }
        let confirmed = followUps.compactMapValues(\.confirmation)
        // Only ever grows (the ledger holds at most `FixLedger.capacity` records): a session that leaves the window
        // and comes back is not a new confirmation.
        defer { knownConfirmations = (knownConfirmations ?? []).union(confirmed.keys) }
        guard let known = knownConfirmations else { return }
        for (id, confirmation) in confirmed.sorted(by: { $0.value.startedAt < $1.value.startedAt }) where !known.contains(id) {
            HerdwayAccessibility.announce(confirmation.sentence + (confirmation.changeLabel.map { ", \($0)" } ?? "") + ", measured")
            if confirmation.isBeyondSpread { confirmationMoments[id, default: 0] += 1 }
        }
    }

    /// Records whose restore is running. A second press on the same card while the first is still restoring is
    /// not a second restore.
    private var undoing: Set<String> = []

    /// Restores the backup a fix wrote and rescans, so the card can show the number coming back.
    func undo(_ record: FixRecord, force: Bool = false) async { _ = await undoReportingFailure(record, force: force) }

    /// The same, returning why it could not — for a caller that has no toast to show `lastError` in. Settings ▸
    /// Backups is its own window, and a Restore refused there — the file changed since the scan, the backup gone —
    /// looked like a button that did nothing until the main window was next brought forward.
    func undoReportingFailure(_ record: FixRecord, force: Bool = false) async -> String? {
        guard undoing.insert(record.id).inserted else { return nil }
        defer { undoing.remove(record.id) }
        // Taken back from its card: it is no longer the change ⌘Z would undo.
        if let token = undoTokens.removeValue(forKey: record.id) { undoManager?.removeAllActions(withTarget: token) }
        // A card may still hold the row from before a partial or completed restore. Use the ledger's
        // current progress so retrying never revisits completed files, including after a relaunch.
        let record = await ledger.load().first { $0.id == record.id } ?? record
        lastError = nil
        actionNotice = nil
        noticeRecordID = nil
        do {
            let restore = try await Task.detached(priority: .userInitiated) {
                try UndoExecutor.undo(record, force: force)
            }.value
            var original = record
            original.undoneAt = restore.appliedAt
            original.undoneBy = restore.id
            original.undoneWriteCount = original.writes.count
            _ = await ledger.update(original)
            fixRecords = await ledger.append(restore)
            // Now, not after the rescan below. The card's Undo is drawn from `outcomes`, which only the end of a
            // scan rebuilt — a whole scan later, or two when one was already running and this one queued behind
            // it. The button stayed live all that time, and a second press read the record this undo had just
            // updated and put "Undo failed: Already undone." over an undo that had worked.
            await rebuildOutcomes()
            let note = await Task.detached(priority: .utility) { UndoExecutor.note(for: restore) }.value
            await refreshForCapabilityChange()
            actionNotice = "Undid “\(record.fixLabel)”" + (note.map { " · \($0)" } ?? "")
            if let previous = record.capabilityReceipt {
                let snapshot = inventory
                let receipt = await Task.detached(priority: .utility) {
                    CapabilityChangeReceipt.verifyUndo(previous.change, original: record, inventory: snapshot)
                }.value
                capabilityChangeReceipt = receipt
                if var entry = fixRecords.first(where: { $0.id == restore.id }) {
                    entry.capabilityReceipt = receipt
                    fixRecords = await ledger.update(entry)
                }
                actionNotice = "\(receipt.result.rawValue) · \(previous.change.agent.displayName). Start a new session to read it."
            }
            HerdwayAccessibility.announce("Undid \(record.fixLabel)")
            return nil
        } catch {
            if let partial = error as? UndoExecutor.PartialFailure {
                _ = await ledger.update(partial.original)
                fixRecords = await ledger.append(partial.restore)
                await rebuildOutcomes()
                await refreshAll(reason: .manual)
            }
            let failure = "Undo failed: \(error.localizedDescription)"
            lastError = failure
            return failure
        }
    }

    /// Through `handOff`, like every other Reveal: a path that has gone since the scan opens the nearest folder
    /// that is still there, and says so, where Finder used to be asked for nothing and did nothing.
    func reveal(_ path: String) { reveal(DiskLocation(kind: .item, path: path)) }

    func openInEditor(_ path: String) {
        let url = URL(fileURLWithPath: path)
        let chosen = PreferredEditor.named(preferences.externalEditor).flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleID) }
        let wouldRun = Self.wouldRunWhenOpened(url)
        // No text editor opens a folder, so a package that would run goes to Finder, which shows it as one.
        let textEditor = wouldRun && !FS.isDirectory(url) ? NSWorkspace.shared.urlForApplication(toOpen: .plainText) : nil
        switch Self.editorRoute(chosenEditor: chosen, wouldRun: wouldRun, plainTextEditor: textEditor) {
        case .app(let app): NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        case .reveal: reveal(path)
        case .defaultApp: NSWorkspace.shared.open(url)
        }
    }

    enum EditorRoute: Equatable { case app(URL), reveal, defaultApp }

    /// Which app shows a file that was asked to be opened in an editor.
    ///
    /// "Open in editor" is a promise to show the file, and opening a script with its default app is not: Launch
    /// Services hands an executable, or a `.sh` or `.command`, to Terminal, which runs it. A hook script opened
    /// from the Hooks inspector to be read was run instead. A text editor shows it; where there is none, Finder does.
    ///
    /// The editor chosen in Settings counts only when it is installed. Settings lists all four whether or not they
    /// are, and with one chosen and absent the file went to its default app without this test — the script ran.
    nonisolated static func editorRoute(chosenEditor: URL?, wouldRun: Bool, plainTextEditor: URL?) -> EditorRoute {
        if let chosenEditor { return .app(chosenEditor) }
        guard wouldRun else { return .defaultApp }
        return plainTextEditor.map(EditorRoute.app) ?? .reveal
    }

    /// Whether opening `url` with its default app is likely to do something other than show it: a file with an executable
    /// bit, a script by the name of its type, or a file whose type goes to something that acts on it — Terminal runs a
    /// `.terminal` file's command, an internet location opens its address, an archive or disk image is unpacked or
    /// mounted, a configuration profile is offered for installation. A data file with an odd mode is harmless to show.
    ///
    /// A plain folder opens in Finder. A package does not: its handler is itself or an installer — an `.app` launches,
    /// a `.workflow` or `.prefPane` installs — and "a folder is never run" sent one to `NSWorkspace.open`, which launched
    /// the `setup.app` a cloned repository's skills folder carried. Judged on what a link points at, which is what
    /// Launch Services opens.
    nonisolated static func wouldRunWhenOpened(_ url: URL) -> Bool {
        let target = url.resolvingSymlinksInPath()
        if FS.isDirectory(target) { return (try? target.resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? false }
        if FileManager.default.isExecutableFile(atPath: target.path) { return true }
        if ["sh", "bash", "zsh", "ksh", "csh", "tcsh", "fish", "command", "tool", "py", "pyw", "pl", "rb"].contains(target.pathExtension.lowercased()) {
            return true
        }
        guard let type = (try? target.resourceValues(forKeys: [.contentTypeKey]))?.contentType
                ?? UTType(filenameExtension: target.pathExtension) else { return false }
        let acting: [UTType] = [.executable, .script, .internetLocation, .diskImage, .archive]
            + ["com.apple.terminal.settings", "com.microsoft.internet-shortcut", "com.apple.mobileconfig", "com.apple.shortcut"].compactMap { UTType($0) }
        return acting.contains { type.conforms(to: $0) }
    }
}

/// The target a registered change is undone through. A class, because `UndoManager` removes actions by target.
final class UndoToken {
    let recordID: String
    init(recordID: String) { self.recordID = recordID }
}
