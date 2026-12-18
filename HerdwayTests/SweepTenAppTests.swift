import Testing
import Foundation
import SwiftUI
@testable import Herdway

/// Regressions for the app-model and UI-logic defects found in the 2026-09-15 sweep. Each was confirmed to fail
/// without its fix.
///
/// Nothing here scans the machine. `AppModel.apply` and `AppModel.undo` ask for a rescan after they write, and a
/// real one walks this Mac's agent folders; the tests that drive them set `isRefreshing` first, so that request is
/// queued behind a scan that is not running and never runs.

// MARK: - Helpers

/// A model for driving fixes: rescans queued rather than run, and a ledger file of its own. The sandbox is one
/// folder for the whole process, and a record this suite applies is stamped "now" — newer than every record
/// `FixDeltaTests.theLedgerSurvivesARestartAndIsCapped` writes into the shared ledger and then reads back first.
@MainActor
private func fixModel(_ purpose: String) -> AppModel {
    let ledger = FixLedger(file: TestSandbox.tempDirectory("\(purpose)-ledger").appending(path: "fix-ledger-v1.json"))
    let m = AppModel(ledger: ledger)
    m.isRefreshing = true
    return m
}

/// Polls `condition` on the main actor until it holds or `timeout` passes, and says which.
@MainActor
private func eventually(for timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

/// A switch a stand-in planner waits on, so a test decides which of two plans finishes first.
private final class PlanGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var done = false
    func hold() { _ = semaphore.wait(timeout: .now() + 10) }
    func release() { semaphore.signal() }
    func finish() { lock.lock(); done = true; lock.unlock() }
    var finished: Bool { lock.lock(); defer { lock.unlock() }; return done }
}

/// The settings file on this Mac, shape for shape: keys in the order Claude Code wrote them.
private let settingsFixture = """
{
  "model": "opus",
  "effortLevel": "xhigh"
}

"""

// MARK: - The change sheet applies what it shows, and closes when it has

/// Two defects in one flow, `ChangePreviewSheet` → `AppModel.applyPendingChange`.
///
/// A stale refusal set `previewNotice`, and nothing cleared it before the next attempt, so a successful apply of
/// the fresh preview took the "changed after the preview" early return: the sheet stayed open over a write that
/// had happened, still saying nothing was written, and a third press was refused as stale by that write.
///
/// And the button applied whatever `pendingChange` held when its task ran. `propose` plans off the main actor, so
/// a slow plan clicked first finished after a fast one clicked second and took its sheet.
@Suite(.sandboxedWrites, .serialized)
@MainActor
struct SweepTenAppChangeSheetTests {
    private func settingsFile(_ purpose: String) throws -> String {
        let file = TestSandbox.tempDirectory(purpose).appending(path: "settings.json")
        try Data(settingsFixture.utf8).write(to: file)
        return file.path
    }

    @Test func aSuccessAfterAStaleRefusalClosesTheSheet() async throws {
        let m = fixModel("sheet-stale")
        let file = try settingsFile("sheet-stale")
        let fix = FixAction(label: "Set effort", kind: .claudeSetting(file: file, key: "effortLevel", jsonValue: "\"max\""))
        let first = try FixPlanner.plan(fix, finding: nil)
        m.pendingChange = first

        // Claude Code rewrites the file while the sheet is open.
        let edited = settingsFixture.replacingOccurrences(of: "\"opus\"", with: "\"sonnet\"")
        try Data(edited.utf8).write(to: URL(fileURLWithPath: file))
        await m.applyPendingChange(first)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == edited, "a stale plan must write nothing")
        #expect(m.previewNotice?.contains("changed after the preview") == true)
        let fresh = try #require(m.pendingChange)
        #expect(fresh != first)

        // The user reads the new preview and applies it.
        await m.applyPendingChange(fresh)
        let written = JSONC.object(at: URL(fileURLWithPath: file))
        #expect(written?["effortLevel"] as? String == "max")
        #expect(written?["model"] as? String == "sonnet")
        #expect(m.pendingChange == nil, "the sheet stayed open over a write that happened")
        #expect(m.previewNotice == nil, "the sheet still says: \(m.previewNotice ?? "")")
        #expect(m.lastError == nil, "\(m.lastError ?? "")")
    }

    @Test func applyOnOneSheetNeverWritesAnotherFixsPlan() async throws {
        let m = fixModel("sheet-shown")
        let shownFile = try settingsFile("sheet-shown"), otherFile = try settingsFile("sheet-other")
        let shown = try FixPlanner.plan(FixAction(label: "Set effort", kind: .claudeSetting(file: shownFile, key: "effortLevel", jsonValue: "\"max\"")), finding: nil)
        let other = try FixPlanner.plan(FixAction(label: "Set model", kind: .claudeSetting(file: otherFile, key: "model", jsonValue: "\"haiku\"")), finding: nil)
        // A proposal that finished late has put another fix's plan in `pendingChange`, and the press is on the
        // sheet that was drawn for `shown`.
        m.pendingChange = other
        await m.applyPendingChange(shown)
        #expect(try String(contentsOfFile: otherFile, encoding: .utf8) == settingsFixture, "a plan the user was not shown was written")
        #expect(try String(contentsOfFile: shownFile, encoding: .utf8) == settingsFixture)
        #expect(m.pendingChange == other, "the other plan's sheet is still there to be read")
    }

    @Test func aPlanThatFinishesLateDoesNotTakeALaterClicksSheet() async throws {
        let m = fixModel("sheet-late")
        let gate = PlanGate()
        let slow = FixAction(label: "Move to Trash", kind: .trash(path: "/tmp/herdway-fixture/logs_2.sqlite"), destructive: true)
        let fast = FixAction(label: "Disable foo for Claude", kind: .claudeSkillOverride(name: "foo", mode: "off"))
        m.planner = { fix, finding in
            if fix == slow { gate.hold() }
            defer { if fix == slow { gate.finish() } }
            return FixPlan(fix: fix, finding: finding, effect: FixPlanner.effect(for: fix.kind), recovery: FixPlanner.recovery(for: fix.kind))
        }
        m.propose(slow)
        m.propose(fast)
        #expect(await eventually { m.pendingChange?.fix == fast })

        gate.release()
        #expect(await eventually { gate.finished })
        // The slow plan's task resumes on the main actor once its planner returns; give it the turns it needs.
        _ = await eventually(for: .milliseconds(300)) { m.pendingChange?.fix == slow }
        #expect(m.pendingChange?.fix == fast, "the Trash plan replaced the sheet of the click that came after it")
    }
}

// MARK: - A project's Codex plugin is not switched in the user's config

/// `PluginInspector` offered every Codex plugin `.codexSetKey`, which writes `~/.codex/config.toml`. A plugin
/// installed in a project takes its state from that project's own `.codex/config.toml`
/// (`InventoryScanner.scanUnpackedPluginDirectories`), so the button wrote `[plugins."foo@project"]` — an id Herdway
/// made up — into the user's file, backed it up, reported success, and the plugin stayed enabled.
@Suite
struct SweepTenAppPluginSwitchTests {
    private func plugin(_ id: String, agent: AgentKind = .codex, scope: ConfigScope, project: String? = nil,
                        enabled: Bool = true) -> PluginRecord {
        PluginRecord(agent: agent, identifier: id, name: String(id.prefix { $0 != "@" }), marketplace: nil, version: nil,
                     path: "/fixture/plugins/\(id)", enabled: enabled, enabledScope: scope, sizeBytes: 0, skillCount: 1,
                     agentCount: 0, commandCount: 0, hookCount: 0, mcpServerCount: 0, description: nil, usageCount: 0,
                     lastUsed: nil, modified: nil, isCached: false, issues: [], scope: scope, projectPath: project)
    }

    @Test func aProjectPluginIsNotOfferedASwitchThatWritesTheUserConfig() {
        #expect(PluginInspector.codexSwitch(for: plugin("foo@project", scope: .project, project: "/Users/me/app")) == nil)
    }

    /// The plugins the user's own file does switch keep the button, with the key they always wrote.
    @Test func userPluginsKeepTheirSwitch() throws {
        let local = try #require(PluginInspector.codexSwitch(for: plugin("foo@local", scope: .user)))
        #expect(local.kind == .codexSetKey(table: "plugins.\"foo@local\"", key: "enabled", literal: "false"))
        let cached = try #require(PluginInspector.codexSwitch(for: plugin("foo@openai-curated", scope: .user, enabled: false)))
        #expect(cached.kind == .codexSetKey(table: "plugins.\"foo@openai-curated\"", key: "enabled", literal: "true"))
        #expect(PluginInspector.codexSwitch(for: plugin("bar@market", agent: .claude, scope: .user)) == nil)
    }
}

// MARK: - A context window out of an agent's file cannot trap a chart

/// `RequestTimelineChart` and `ContextSparkline` decided whether to draw the window rule with `(w * 6) / 10`.
/// The window comes from Codex's `model_context_window` through `JSONC.int`, which accepts any integer under 9e18,
/// and `w * 6` traps above `Int.max / 6`: selecting such a session, or opening Live Runtime while it ran, killed
/// the app.
@Suite
@MainActor
struct SweepTenAppContextWindowTests {
    private let window = 2_000_000_000_000_000_000

    @Test func aLiveSessionSparklineDrawsUnderAnImpossibleWindow() {
        #expect(window < 9_000_000_000_000_000_000 && window > Int.max / 6)
        let chart = ContextSparkline(points: [40_000, 90_000], window: window).frame(width: 240)
        #expect(ImageRenderer(content: chart).cgImage != nil)
    }

    @Test func theTimelineChartDrawsUnderAnImpossibleWindow() {
        var timeline = SessionTimeline(recordID: "codex|fixture", agent: .codex, contextWindow: window, hasParts: false)
        timeline.points = [RequestPoint(index: 1, requestKey: "t1", context: 40_000, isBaseline: true),
                           RequestPoint(index: 2, requestKey: "t2", context: 90_000)]
        let chart = RequestTimelineChart(timeline: timeline).frame(width: 640, height: 260)
        #expect(ImageRenderer(content: chart).cgImage != nil)
    }
}

// MARK: - Undo stops being offered once it has run

/// The card's Undo is drawn from `outcomes`, which only the end of a rescan rebuilt. For the whole rescan the
/// button stayed live, and a second press read the record the first had just updated and put "Undo failed:
/// Already undone." over an undo that had worked. Pressed before the ledger was updated, the second press restored
/// the backup a second time or was refused as a file that had "changed since this fix ran".
@Suite(.sandboxedWrites, .serialized)
@MainActor
struct SweepTenAppUndoTests {
    /// A fix applied the way a card applies one, with the ledger row it recorded.
    private func applied(_ purpose: String) async throws -> (AppModel, FixRecord, String) {
        let m = fixModel(purpose)
        let file = TestSandbox.tempDirectory(purpose).appending(path: "settings.json").path
        try Data(settingsFixture.utf8).write(to: URL(fileURLWithPath: file))
        let fix = FixAction(label: "Set effort · \(purpose)", kind: .claudeSetting(file: file, key: "effortLevel", jsonValue: "\"max\""))
        await m.apply(fix, plan: try FixPlanner.plan(fix, finding: nil))
        let record = try #require(m.fixRecords.first { $0.fixLabel == fix.label })
        #expect(m.outcomes.first { $0.recordID == record.id }?.undo == .available)
        return (m, record, file)
    }

    @Test func theCardStopsOfferingUndoAsSoonAsTheRestoreLands() async throws {
        let (m, record, file) = try await applied("undo-card")
        await m.undo(record)
        #expect(m.lastError == nil, "\(m.lastError ?? "")")
        #expect(try String(contentsOfFile: file, encoding: .utf8) == settingsFixture)
        let state = m.outcomes.first { $0.recordID == record.id }?.undo
        #expect(state?.isUndoneState == true, "the card still offers Undo: \(String(describing: state))")
    }

    @Test func aSecondPressWhileTheFirstRunsIsNotASecondRestore() async throws {
        let (m, record, file) = try await applied("undo-twice")
        async let first: Void = m.undo(record)
        async let second: Void = m.undo(record)
        _ = await (first, second)
        #expect(m.lastError == nil, "\(m.lastError ?? "")")
        #expect(try String(contentsOfFile: file, encoding: .utf8) == settingsFixture)
        #expect(m.fixRecords.filter { $0.origin == .undo(of: record.id) }.count == 1)
    }
}

// MARK: - The daily chart stacks every day the same way

/// Swift Charts stacks a day's bars in the order the points arrive, and `buildDailyPoints` sorted by day only,
/// leaving each day's agents in the order of a dictionary Swift seeds per process — Claude under Codex on some
/// days, over it on others, dealt again on every launch.
@Suite
@MainActor
struct SweepTenAppDailyChartOrderTests {
    private let base = Date(timeIntervalSince1970: 1_788_000_000)

    private func record(_ agent: AgentKind, day: Int) -> SessionRecord {
        let at = base.addingTimeInterval(Double(day) * 86_400 + 3_600)
        return SessionRecord(agent: agent, sessionId: "\(agent.rawValue)-\(day)", projectPath: "/p", title: "t", firstPrompt: "",
                             startedAt: at, endedAt: at, models: [], usage: TokenUsage(input: 1_000), costEstimate: 0.01,
                             turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                             agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                             contextWindow: nil, transcriptPath: "/t/\(agent.rawValue)-\(day)", transcriptBytes: 0,
                             cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
    }

    @Test func eachDayStacksTheAgentsInTheLegendsOrder() {
        let records = (0..<30).flatMap { day in [AgentKind.antigravity, .codex, .claude].map { record($0, day: day) } }
        let points = AppModel.buildDailyPoints(records)
        let rank = Dictionary(uniqueKeysWithValues: AgentKind.allCases.enumerated().map { ($1, $0) })
        let misordered = zip(points, points.dropFirst())
            .filter { $0.day == $1.day && rank[$0.agent]! > rank[$1.agent]! }
            .map { "\($0.agent.rawValue) under \($1.agent.rawValue) on \($0.day.formatted(date: .numeric, time: .omitted))" }
        #expect(misordered.isEmpty, "\(misordered.count) of 30 days stacked out of legend order: \(misordered.prefix(3))")
        #expect(AppModel.buildDailyPoints(records.reversed()).map(\.id) == points.map(\.id))
    }
}

// MARK: - "N measured" is a count of the servers on the tile

/// The Overview's MCP tile printed the enabled servers and, under them, `benchResults.values.filter(\.ok).count`
/// — every successful result `BenchStore` has ever kept, for servers since removed or disabled as well.
@Suite
@MainActor
struct SweepTenAppMeasuredServersTests {
    private func server(_ name: String, enabled: Bool) -> MCPServerRecord {
        MCPServerRecord(agent: .claude, scope: .user, projectPath: nil, pluginId: nil, name: name, transport: .stdio,
                        command: "npx", args: [name], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [],
                        enabled: enabled, enabledReason: nil, sourceFile: "/x/.claude.json", startupTimeoutSec: nil,
                        toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: "/bin/echo",
                        commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    private func bench(_ id: String, ok: Bool) -> MCPBenchResult {
        MCPBenchResult(serverId: id, date: Date(), ok: ok, error: ok ? nil : "timed out", initializeMs: 120, toolsListMs: 5,
                       totalMs: 130, toolCount: 1, resourceCount: 0, promptCount: 0, schemaBytes: 10,
                       schemaTokensEstimate: 4, serverName: nil, serverVersion: nil, protocolVersion: nil, tools: [],
                       stderrTail: "", resolvedCommand: nil)
    }

    @Test func measuredCountsOnlyTheEnabledServersTheTileCounts() {
        let m = AppModel()
        let docs = server("docs", enabled: true), repl = server("repl", enabled: true), off = server("off", enabled: false)
        let removed = server("removed", enabled: true)
        m.inventory.mcpServers = [docs, repl, off]
        m.benchResults = [docs.id: bench(docs.id, ok: true), repl.id: bench(repl.id, ok: false),
                          off.id: bench(off.id, ok: true), removed.id: bench(removed.id, ok: true)]
        #expect(m.inventory.mcpServers.filter(\.enabled).count == 2)
        #expect(m.measuredServerCount == 1)
    }
}

// MARK: - The menu bar brings back the window that is open

/// `MenuBarContentView` opens the main window with `openWindow(id: "main")`. On a `WindowGroup` that makes a new
/// window every time: a probe with this app's scene shape went from one window to three after two calls, where a
/// `Window` stayed at one and still reopened from a Dock `reopen` event once closed.
@Suite
struct SweepTenAppMainWindowTests {
    @Test func theMainSceneIsOneWindow() {
        let scenes = String(describing: HerdwayApp.Body.self)
        #expect(!scenes.contains("WindowGroup<"), "\(scenes)")
        #expect(scenes.contains("Window<"), "\(scenes)")
    }
}

// MARK: - A config change made during a scan is scanned

/// `DirectoryWatcher` reports a burst of writes once and never again, and the model dropped that report whenever a
/// scan was running. A change made while a scan — or the automatic bench at its end — was still going was never
/// scanned until some unrelated write.
@Suite
@MainActor
struct SweepTenAppFileChangeTests {
    @Test func aFileChangeDuringAScanIsKeptForThePassAfterIt() async {
        let m = AppModel()
        m.isRefreshing = true
        await m.refreshAll(reason: .fileChange)
        #expect(m.pendingRefresh == .fileChange)
    }

    /// Kept, but never in place of a deliberate request: `.manual` is what forces the disk audit.
    @Test func aFileChangeDoesNotReplaceAManualRequest() async {
        let m = AppModel()
        m.isRefreshing = true
        await m.refreshAll(reason: .manual)
        await m.refreshAll(reason: .fileChange)
        #expect(m.pendingRefresh == .manual)
    }
}
