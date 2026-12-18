import Testing
import Foundation
import SwiftUI
@testable import Herdway

/// Regressions for T20 of `docs/PRIORITIES-4.md`: four screens that showed less than Herdway held.
///
/// Each fixture is the shape of the real input, measured on this Mac on 2026-09-07/08 and cited in the test
/// it belongs to — a Codex compaction marker, a spawned thread's injected envelope, a state-database row
/// whose title arrives after the rollout is finished.

// MARK: - The Codex counter that reads zero

/// Codex writes a `token_count` immediately after it compacts a thread whose `last_token_usage` is zero in
/// every component but `total_tokens`, the size of the history it kept. `ProcessMonitor` took
/// `input_tokens` verbatim, so the Live Runtime card read "Context 0 / 258K" for a thread at 63 % of its
/// window.
///
/// Reaching back for the newest non-zero counter — the fix `PRIORITIES-4.md` §5 T20 (2) prescribed — is
/// wrong by more and always in the same direction. Over this Mac's rollouts all 1,529 zeroed counters follow
/// a `compacted` or `context_compacted` record, and in 1,482 of the 1,526 that have a later turn the context
/// that resumes is *smaller* than the zeroed event's `total_tokens`. On the thread the plan measured, the
/// counter before the zero says 250,727 against the 20,039 actually retained.
@Suite(.sandboxedWrites)
struct CodexContextReadingTests {
    private func info(input: Int, total: Int, window: Int = 258_400) -> [String: Any] {
        ["last_token_usage": ["input_tokens": input, "cached_input_tokens": 0, "output_tokens": 0,
                              "reasoning_output_tokens": 0, "total_tokens": total],
         "total_token_usage": ["input_tokens": 12_640_603, "output_tokens": 47_435],
         "model_context_window": window]
    }

    @Test func anOrdinaryCounterReadsItsInputTokens() throws {
        let r = try #require(CodexSessions.contextReading(fromInfo: info(input: 165_854, total: 166_101)))
        #expect(r.tokens == 165_854)
        #expect(!r.justCompacted)
    }

    /// The exact event from `rollout-2026-09-06T09-24-53-01a076e4…jsonl` at 2026-09-08T03:08:33.363Z.
    @Test func aCompactionMarkerReadsTheHistoryItKept() throws {
        let r = try #require(CodexSessions.contextReading(fromInfo: info(input: 0, total: 20_039)))
        #expect(r.tokens == 20_039)
        #expect(r.justCompacted)
    }

    /// Zero everywhere is not a context of zero; it is a counter that says nothing.
    @Test func aCounterWithNoNumbersAtAllReadsNothing() {
        #expect(CodexSessions.contextReading(fromInfo: info(input: 0, total: 0)) == nil)
        #expect(CodexSessions.contextReading(fromInfo: ["model_context_window": 258_400]) == nil)
    }

    private func line(_ ts: String, _ payload: String) -> String {
        "{\"timestamp\":\"\(ts)\",\"type\":\"event_msg\",\"payload\":\(payload)}"
    }
    private func counter(_ ts: String, input: Int, total: Int) -> String {
        line(ts, "{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":1000,\"cached_input_tokens\":0,\"output_tokens\":0,\"reasoning_output_tokens\":0},\"last_token_usage\":{\"input_tokens\":\(input),\"cached_input_tokens\":0,\"output_tokens\":0,\"reasoning_output_tokens\":0,\"total_tokens\":\(total)},\"model_context_window\":258400}}")
    }
    /// A rate-limit refresh: a `token_count` with `info: null`, which carries no usage at all.
    private func refresh(_ ts: String) -> String {
        line(ts, "{\"type\":\"token_count\",\"info\":null,\"rate_limits\":{\"limit_id\":\"codex\"}}")
    }

    @Test func theLiveReaderTakesTheNewestCounterThatSaysSomething() throws {
        let dir = TestSandbox.tempDirectory("codex-live")
        let f = dir.appending(path: "rollout-2026-09-08T03-00-00-live.jsonl")
        try [counter("2026-09-08T03:04:37.275Z", input: 250_727, total: 251_165),
             counter("2026-09-08T03:08:33.363Z", input: 0, total: 20_039),
             refresh("2026-09-08T03:08:34.000Z")]           // newest, and it says nothing
            .joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let r = try #require(CodexSessions.liveContext(rollout: f))
        #expect(r.tokens == 20_039)                          // not 0, and not the 250,727 before the compaction
        #expect(r.justCompacted)
    }

    @Test func theLiveReaderReturnsNothingWhenNoCounterHasLanded() throws {
        let dir = TestSandbox.tempDirectory("codex-live-empty")
        let f = dir.appending(path: "rollout-2026-09-08T03-00-00-empty.jsonl")
        try [refresh("2026-09-08T03:00:00.000Z")].joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        #expect(CodexSessions.liveContext(rollout: f) == nil)
        #expect(CodexSessions.liveContext(rollout: dir.appending(path: "absent.jsonl")) == nil)
    }

    /// The same rule in the index: a thread whose last counter is a compaction marker used to be stored with
    /// `lastContextTokens == 0`, and the Sessions and Projects tables printed that as its final context.
    @Test func anIndexedThreadEndingInACompactionKeepsANonZeroContext() throws {
        let dir = TestSandbox.tempDirectory("codex-index-compaction")
        let f = dir.appending(path: "rollout-2026-09-08T03-00-00-idx.jsonl")
        try ["{\"timestamp\":\"2026-09-08T03:00:00.000Z\",\"type\":\"session_meta\",\"payload\":{\"id\":\"idx\",\"cwd\":\"/tmp/p\",\"timestamp\":\"2026-09-08T03:00:00.000Z\"}}",
             counter("2026-09-08T03:04:37.275Z", input: 250_727, total: 251_165),
             counter("2026-09-08T03:08:33.363Z", input: 0, total: 20_039)]
            .joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let r = try #require(CodexSessions.record(for: RoundFourFixtures.thread(f, id: "idx", title: "t")))
        #expect(r.lastContextTokens == 20_039)
        #expect(r.contextWindow == 258_400)
    }
}

// MARK: - The request inside an envelope

/// Ten of the twelve newest Codex rows read "Untitled thread" and 663 more read "Sub-agent thread", while
/// their rollouts carried the request. Two causes, both here: the text is wrapped, and the record was cached
/// against the rollout alone. See `CodexSessions.requestText` for the measured shapes.
@Suite(.sandboxedWrites)
struct CodexTitleTests {
    /// 51 of 120 threads with no stored text open with exactly this: two injected blocks and nothing else.
    private let plugins = "<recommended_plugins>\nHere is a list of plugins that are available but not installed.\n\n- Airtable (airtable@openai-curated-remote)\n</recommended_plugins>"
    private let environment = "<environment_context>\n  <cwd>/Users/me/p</cwd>\n  <shell>zsh</shell>\n</environment_context>"
    /// 53 of 120 add the project's AGENTS.md between them, under a markdown heading.
    private let agentsMd = "# AGENTS.md instructions\n\n<INSTRUCTIONS>\nDefault Codex workflow.\n</INSTRUCTIONS>"

    @Test func anEnvelopeWithNothingAfterItYieldsNothing() {
        #expect(CodexSessions.requestText(plugins + environment).isEmpty)
        #expect(CodexSessions.requestText(plugins + agentsMd + environment).isEmpty)
    }

    @Test func theRequestAfterAnEnvelopeIsTheRequest() {
        let raw = plugins + "\n\nPlease continue to deliver high-quality work on the Q4 benchmark task.\nSecond line."
        #expect(CodexSessions.requestText(raw) == "Please continue to deliver high-quality work on the Q4 benchmark task.")
    }

    /// A message with attachments arrives as a manifest; the request is under "## My request:".
    /// 8 of the 8 threads here whose stored title takes that shape.
    @Test func aPasteManifestYieldsTheRequestUnderIt() {
        let raw = "# Files pasted by the user:\n\n## \"# Sample Project — Core Prompt…\": /Users/me/.codex/attachments/x/pasted-text.txt\n\n## My request:\nPlease further optimize Sample Project."
        #expect(CodexSessions.requestText(raw) == "Please further optimize Sample Project.")
    }

    @Test func theUsersOwnWordsAreLeftAlone() {
        #expect(CodexSessions.requestText("Please kill the background processes for the DemoApp package.")
                == "Please kill the background processes for the DemoApp package.")
        // An unterminated angle bracket is likelier to be the user's text than an envelope, so it stays.
        #expect(CodexSessions.requestText("<3 this bug") == "<3 this bug")
        // A heading with no block after it is the user's heading.
        #expect(CodexSessions.requestText("# My plan\n\nStep one.") == "# My plan")
        #expect(CodexSessions.requestText("   \n\n  ").isEmpty)
    }

    @Test func aBlockInsideARequestIsNotStripped() {
        // Only the run of blocks the message opens with is an envelope.
        #expect(CodexSessions.requestText("Fix the parser for <tag>x</tag> input") == "Fix the parser for <tag>x</tag> input")
    }

    @Test func theTitleTakesTheFirstSourceWithWords() {
        // Codex's own short name wins outright.
        #expect(CodexSessions.title(name: "Fix CI config tests", stored: ["# Files pasted by the user:"],
                                    fromRollout: "", isSubagent: false) == "Fix CI config tests")
        // Then the stored opening text, unwrapped.
        #expect(CodexSessions.title(name: "", stored: [plugins, "Please optimize this."],
                                    fromRollout: "", isSubagent: false) == "Please optimize this.")
        // Then the rollout.
        #expect(CodexSessions.title(name: "", stored: ["", ""], fromRollout: "Analyze the tmp folder.",
                                    isSubagent: false) == "Analyze the tmp folder.")
    }

    /// A thread Codex spawned is named by Codex: its task never reaches the rollout, so there is no request to
    /// quote. 652 of the 667 threads here with no request text carry `agent_role`/`agent_nickname`, which is
    /// why 505 rows all read "Sub-agent thread". Both halves are Codex's own strings; nothing is composed.
    @Test func aSpawnedThreadWithNoRequestUsesCodexsOwnNameForIt() {
        #expect(CodexSessions.title(name: "", stored: [plugins + agentsMd + environment], fromRollout: "",
                                    isSubagent: true, agentRole: "apex-hostile-reviewer", agentNickname: "Peirce")
                == "apex-hostile-reviewer · Peirce")
        #expect(CodexSessions.title(name: "", stored: [""], fromRollout: "", isSubagent: true,
                                    agentRole: "", agentNickname: "Locke") == "Locke")
        // Only when Codex named nothing either.
        #expect(CodexSessions.title(name: "", stored: [""], fromRollout: "", isSubagent: true) == "Sub-agent thread")
        #expect(CodexSessions.title(name: "", stored: [""], fromRollout: "", isSubagent: false) == "Untitled conversation")
    }

    /// A spawned thread has no `user_message` events at all — 0 of 260 sampled — so the request is only in a
    /// `response_item` user message, behind the envelope, and often not in the first one.
    @Test func aSpawnedRolloutsRequestBecomesItsTitleAndItsPrompt() throws {
        let dir = TestSandbox.tempDirectory("codex-spawned")
        let f = dir.appending(path: "rollout-2026-09-08T03-00-00-spawn.jsonl")
        func userItem(_ text: String) -> String {
            let escaped = String(data: try! JSONSerialization.data(withJSONObject: [text], options: []), encoding: .utf8)!
            return "{\"timestamp\":\"2026-09-08T03:00:01.000Z\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\(escaped.dropFirst().dropLast())}]}}"
        }
        try ["{\"timestamp\":\"2026-09-08T03:00:00.000Z\",\"type\":\"session_meta\",\"payload\":{\"id\":\"spawn\",\"parent_thread_id\":\"parent\",\"cwd\":\"/tmp/p\",\"timestamp\":\"2026-09-08T03:00:00.000Z\"}}",
             userItem(plugins + environment),
             userItem("Please continue to deliver high-quality work on the benchmark evaluation task.")]
            .joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        var t = RoundFourFixtures.thread(f, id: "spawn", title: "")
        t.threadSource = "subagent"
        t.isSubagent = true
        let r = try #require(CodexSessions.record(for: t))
        #expect(r.title == "Please continue to deliver high-quality work on the benchmark evaluation task.")
        #expect(r.firstPrompt == "Please continue to deliver high-quality work on the benchmark evaluation task.")
        #expect(r.isChild)
    }
}

// MARK: - The record that never looked at the database again

/// Codex fills a thread's `title` and later its `name` after the thread has started, and by then the rollout
/// is finished. Fingerprinting the rollout alone froze each record at whatever the state database held the
/// first time Herdway saw it: on 2026-09-07, 935 of the 1,590 Codex rows reading "Untitled thread" had a title
/// in `state_5.sqlite` at that moment, including nine of the ten newest.
@Suite(.sandboxedWrites)
struct CodexCacheKeyTests {
    @Test func aTitleArrivingLaterChangesTheThreadsFingerprint() {
        let before = RoundFourFixtures.thread(URL(fileURLWithPath: "/tmp/r.jsonl"), id: "t", title: "")
        var withTitle = before; withTitle.title = "Please analyze the tmp folder."
        var withName = before; withName.name = "Analyze tmp folder"
        var withRole = before; withRole.agentRole = "explorer"
        #expect(before.stateFingerprint != withTitle.stateFingerprint)
        #expect(before.stateFingerprint != withName.stateFingerprint)
        #expect(before.stateFingerprint != withRole.stateFingerprint)
        #expect(withTitle.stateFingerprint == withTitle.stateFingerprint)
    }

    /// The fingerprints are written to the session cache, so the hash has to mean the same thing next launch.
    /// `hashValue` is seeded per process and would miss on every entry.
    @Test func theHashIsTheSameInEveryProcess() {
        #expect(SessionIndexer.stableHash("") == "33niihzj4ux45")
        #expect(SessionIndexer.stableHash("Analyze tmp folder") == SessionIndexer.stableHash("Analyze tmp folder"))
        #expect(SessionIndexer.stableHash("a") != SessionIndexer.stableHash("b"))
    }
}

// MARK: - Screens that show what they hold

@Suite(.sandboxedWrites)
struct ScreenCapacityTests {
    /// The Projects list showed 3 of 382 with nothing selected, which `CORE.md` §3 item 10 recorded on
    /// 2026-09-05 as a data problem. It was not: the `HSplitView` took the height of its empty-state
    /// placeholder, and the list scrolled every project it held through the three rows that fit. This asserts
    /// the half a test can reach — the list is given all of them — and the layout half is verified by capture,
    /// since `ContentUnavailableView`'s height is AppKit's to decide.
    @Test func theProjectListIsGivenEveryProjectTheAssemblerReturned() {
        let projects = (0..<40).map { i in
            ProjectRecord(path: "/tmp/p\(i)", name: "p\(i)", exists: i % 10 != 0, isGitRepo: false, agents: [:],
                          localSkillCount: 0, localAgentCount: 0, localCommandCount: 0, localHookCount: 0,
                          localMCPCount: 0, instructionFileCount: 0, hasProjectMCPJson: false, lastUsed: nil)
        }
        #expect(ProjectsView.rows(projects, search: "", hideMissing: false).count == 40)
        // `hideMissing` removes only the folders that are gone: 4 of the 40 here.
        #expect(ProjectsView.rows(projects, search: "", hideMissing: true).count == 36)
        #expect(ProjectsView.rows(projects, search: "p7", hideMissing: false).map(\.name) == ["p7"])
    }

    /// A `Table` fills whatever height it is offered and stripes all of it, so the Hooks view's three hooks
    /// painted rows to the bottom of a 200-point pane. The height is a cap, not a fixed size, so a table with
    /// more rows than fit still scrolls.
    @Test func aTableIsCappedAtItsOwnRows() {
        // 3 × 24 + 34: the header and the inset style's padding above the first row, as AppKit lays them out
        // (`TablesShowEveryRowTests` measures them; this was 30, which cut 3 pt off a last row).
        #expect(TableMetrics.height(rows: 3) == CGFloat(106))
        #expect(TableMetrics.height(rows: 40) == CGFloat(994))
        // An empty table is still a header, not nothing.
        #expect(TableMetrics.height(rows: 0) == CGFloat(58))
    }
}

enum RoundFourFixtures {
    static func thread(_ f: URL, id: String, title: String) -> CodexSessions.Thread {
        CodexSessions.Thread(id: id, rolloutPath: f.path, createdAt: Date(), updatedAt: Date(), cwd: "/tmp/p",
                             title: title, tokensUsed: 0, model: nil, gitBranch: nil, cliVersion: "0.153.4",
                             firstUserMessage: "", archived: false, isSubagent: false, source: "cli")
    }
}

/// Quick navigation accepts familiar task names as well as the sidebar's technical labels — including the
/// six destinations that are no longer sidebar rows.
struct QuickNavigationTests {
    @Test func findsDestinationsUsingEverySearchWord() {
        #expect(NavDestination.matching("  LIVE   processes ").map(\.id) == ["runtime"])
        #expect(NavDestination.matching("health").map(\.id) == ["doctor"])
        #expect(NavDestination.matching("TOKEN usage").map(\.id) == ["sessions"])
        #expect(NavDestination.matching("server performance").map(\.id) == ["inventory/mcp"])
    }

    /// T23's acceptance: folding six sections into one must not make them unfindable by name.
    @Test func theFoldedDestinationsAreStillFoundByTheirOwnNames() {
        #expect(NavDestination.matching("hooks").map(\.id) == ["inventory/hooks"])
        #expect(NavDestination.matching("plugins").map(\.id) == ["inventory/plugins"])
        #expect(NavDestination.matching("sub-agents").map(\.id) == ["inventory/subagents"])
        #expect(NavDestination.matching("switches").map(\.id) == ["agents/switches"])
        #expect(NavDestination.matching("commands").map(\.id) == ["inventory/rules"])
    }

    @Test func blankSearchRestoresDestinationsAndUnknownSearchIsEmpty() {
        #expect(NavDestination.matching(" \n ").count == NavDestination.all.count)
        #expect(NavDestination.all.count == 14)          // 7 sections + 6 inventory tabs + Switches
        #expect(NavDestination.matching("no-such-destination").isEmpty)
        #expect(NavDestination.matching("health sessions").isEmpty)
    }
}

/// T23. Thirteen sidebar rows became seven, and nothing lost its address.
@Suite(.sandboxedWrites)
struct SidebarFoldingTests {
    @Test func theSidebarIsSevenRowsInOrder() {
        #expect(SidebarSection.allCases.count == 7)
        #expect(SidebarSection.allCases == [.overview, .doctor, .projects, .sessions, .runtime, .inventory, .agents])
    }

    /// Every name the thirteen-section build accepted still resolves, and lands where it used to.
    @Test func everyLaunchSectionArgumentStillResolves() {
        let expected: [String: String] = [
            "overview": "overview", "doctor": "doctor", "projects": "projects", "sessions": "sessions",
            "runtime": "runtime", "agents": "agents", "inventory": "inventory",
            "skills": "inventory/skills", "subagents": "inventory/subagents", "mcp": "inventory/mcp",
            "rules": "inventory/rules", "hooks": "inventory/hooks", "plugins": "inventory/plugins",
            "switches": "agents/switches",
        ]
        for (name, id) in expected {
            #expect(NavDestination.resolve(name)?.id == id, "\(name)")
        }
        #expect(NavDestination.resolve("  HOOKS ")?.id == "inventory/hooks")
        #expect(NavDestination.resolve("no-such-section") == nil)
    }

    /// A window that remembers a section that no longer exists opens the tab that holds it, never a blank
    /// screen, and the stored value is rewritten to the canonical one so it is translated only once.
    @MainActor @Test func legacyWindowSelectionsMigrateInsteadOfBlanking() {
        let hooks = ContentView.restore(selection: "hooks", inventoryTab: "skills", agentsTab: "installed")
        #expect(hooks.section == .inventory)
        #expect(hooks.inventory == .hooks)

        let switches = ContentView.restore(selection: "switches", inventoryTab: "skills", agentsTab: "installed")
        #expect(switches.section == .agents)
        #expect(switches.agents == .switches)

        // A tab the window already remembered survives a selection that does not name one.
        let kept = ContentView.restore(selection: "inventory", inventoryTab: "plugins", agentsTab: "switches")
        #expect(kept.section == .inventory)
        #expect(kept.inventory == .plugins)
        #expect(kept.agents == .switches)

        // Anything unrecognisable lands on the Overview rather than nowhere.
        let junk = ContentView.restore(selection: "🙂", inventoryTab: "nonsense", agentsTab: "nonsense")
        #expect(junk.section == .overview)
        #expect(junk.inventory == .skills)
        #expect(junk.agents == .installed)
    }

    /// The six numbers that were sidebar badges are the same numbers, now on the picker. No sum of them is
    /// invented for the Inventory row.
    @MainActor
    @Test func theInventoryCountsAreTheOldSidebarBadges() {
        let model = AppModel()
        model.inventory.skills = []
        #expect(model.sidebarBadge(for: .inventory) == nil)
        #expect(model.sidebarBadge(for: .agents) == nil)
        #expect(model.sidebarBadge(for: .overview) == nil)
        #expect(model.inventoryCount(.skills) == model.inventory.skills.count)
        #expect(model.inventoryCount(.subagents) == model.inventory.subagents.count)
        #expect(model.inventoryCount(.mcp) == model.inventory.mcpServers.count)
        #expect(model.inventoryCount(.rules) == model.inventory.instructionFiles.count + model.inventory.commands.count)
        #expect(model.inventoryCount(.hooks) == model.inventory.hooks.count)
        #expect(model.inventoryCount(.plugins) == model.inventory.plugins.count)
        #expect(model.sidebarBadge(for: .projects) == model.inventory.projects.filter(\.exists).count)
    }

    /// Opening a tab through the model carries the tab with the section, and a plain section request clears
    /// any tab left over from an earlier one.
    @MainActor
    @Test func aDestinationCarriesItsTabAndAPlainSectionClearsIt() {
        let model = AppModel()
        model.navigate(to: .inventory(.hooks))
        #expect(model.sectionRequest == .inventory)
        #expect(model.inventoryTabRequest == .hooks)
        model.navigate(to: .switchesTab)
        #expect(model.sectionRequest == .agents)
        #expect(model.agentsTabRequest == .switches)
        #expect(model.inventoryTabRequest == nil)
        model.navigate(to: .doctor)
        #expect(model.sectionRequest == .doctor)
        #expect(model.inventoryTabRequest == nil)
        #expect(model.agentsTabRequest == nil)
    }
}

/// Exercise AppKit's layout passes as well as the data filters. An expanding placeholder inside a
/// vertically fixed view used to oscillate the Projects split view's intrinsic size during navigation.
@Suite(.sandboxedWrites, .serialized)
@MainActor
struct WorkspaceLayoutTests {
    @Test func projectBrowserAndDetailKeepStableConstraints() throws {
        let model = AppModel()
        let project = ProjectRecord(path: "/tmp/herdway-layout-fixture", name: "Layout fixture", exists: true,
                                    isGitRepo: true, agents: [.claude: ProjectAgentUsage(sessions: 12), .codex: ProjectAgentUsage(sessions: 24)], localSkillCount: 0, localAgentCount: 0,
                                    localCommandCount: 0, localHookCount: 0, localMCPCount: 0,
                                    instructionFileCount: 0, hasProjectMCPJson: false, lastUsed: nil)
        model.inventory.projects = [project]
        try checkLayout(ProjectsView().environmentObject(model), name: "projects")
        try checkLayout(ProjectDetail(project: project).environmentObject(model).groupBoxStyle(HerdwayCardStyle()), name: "project-detail")
    }

    @Test func overviewDoctorAndPaletteFitBothAppearances() throws {
        let model = AppModel()
        model.lastRefresh = Date()
        model.inventory.agents = AgentKind.allCases.map {
            AgentStatus(kind: $0, homeExists: true, cliPath: nil, version: "1.0", homePath: "/tmp/fixture",
                        dataSizeBytes: 0, lastActivity: nil)
        }
        model.findings = [DoctorFinding(id: "layout-fixture", severity: .medium, category: .context, agent: .claude,
            title: "A long instruction file is worth a look", detail: String(repeating: "Review the instructions that load at the start of a session. ", count: 8),
            evidence: ["Fixture evidence for layout verification"], paths: [], fixes: [], reclaimBytes: nil)]
        model.findings += [
            DoctorFinding(id: "broken-server", severity: .high, category: .performance, agent: .codex,
                          title: "MCP server command not found: project-tools",
                          detail: "The configured launcher is missing. Review the path, or disable this server until you need it.",
                          evidence: ["Fixture: launcher not found on the login PATH"], paths: [],
                          fixes: [FixAction(label: "Disable server", kind: .codexMCPEnabled(name: "fixture", enabled: false))], reclaimBytes: nil),
            DoctorFinding(id: "quota-fixture", severity: .high, category: .performance, agent: .claude,
                          title: "Claude weekly quota is 92 % used", detail: "A cached reading from the agent. Check the provider for a current allowance.",
                          evidence: [], paths: [], fixes: [], reclaimBytes: nil, limitation: .vendorQuota),
            DoctorFinding(id: "security-fixture", severity: .high, category: .security, agent: .claude,
                          title: "A skill contains patterns worth a review", detail: "Inspect the matched lines before deciding whether to keep this skill enabled.",
                          evidence: ["Fixture only: no real skill was scanned"], paths: [], fixes: [], reclaimBytes: nil)
        ]
        model.dailyPoints = (0..<14).map { day in
            DailyTokensChart.Point(id: "day-\(day)", day: Date(timeIntervalSince1970: 1_780_272_000 + Double(day) * 86_400),
                                   agent: day.isMultiple(of: 2) ? .claude : .codex, tokens: 10_000 + day * 2000, cost: Double(day) + 0.5)
        }
        try checkLayout(DailyTokensChart(points: model.dailyPoints), name: "daily-chart", sizes: [NSSize(width: 760, height: 260)])
        for scheme in [ColorScheme.light, .dark] {
            try checkLayout(OverviewView().environmentObject(model).groupBoxStyle(HerdwayCardStyle()).preferredColorScheme(scheme), name: "overview-\(scheme)")
            try checkLayout(DoctorView().environmentObject(model).preferredColorScheme(scheme), name: "doctor-\(scheme)")
            try checkLayout(HerdwayLimitsView().preferredColorScheme(scheme), name: "limits-\(scheme)",
                            sizes: [NSSize(width: 650, height: 620)])
            try checkLayout(SuiteShowcaseSheet().environmentObject(model).preferredColorScheme(scheme), name: "suite-\(scheme)",
                            sizes: [NSSize(width: 560, height: 540)])
        }
        try checkLayout(QuickNavigationView(navigate: { _ in }), name: "quick-navigation", sizes: [NSSize(width: 560, height: 510)])
    }

    @Test func exportedArtworkKeepTheirTransparentBackgrounds() throws {
        for artwork in HerdwayArtwork.allCases {
            let png = try artwork.pngData()
            #expect(Array(png.prefix(8)) == [137, 80, 78, 71, 13, 10, 26, 10])
            let bitmap = try #require(NSBitmapImageRep(data: png))
            #expect(bitmap.hasAlpha)
            #expect(bitmap.pixelsWide >= 1024 && bitmap.pixelsHigh >= 1024)
            // Exercise the bundled asset -> native image -> saved PNG path. A painted checkerboard
            // can look transparent in a preview but would fail these actual alpha checks.
            #expect(try #require(bitmap.colorAt(x: 0, y: 0)).alphaComponent == 0)
            #expect(try #require(bitmap.colorAt(x: bitmap.pixelsWide - 1, y: bitmap.pixelsHigh - 1)).alphaComponent == 0)
            #expect(try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)).alphaComponent > 0.9)
        }
    }

    private func checkLayout<V: View>(_ root: V, name: String,
                                      sizes: [NSSize] = [NSSize(width: 820, height: 640), NSSize(width: 1180, height: 860)]) throws {
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: sizes[0]), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for size in sizes {
            window.setContentSize(size)
            var previousSize: NSSize?
            for _ in 0..<4 {
                host.needsLayout = true
                window.contentView?.layoutSubtreeIfNeeded()
                window.updateConstraintsIfNeeded()
                if let previousSize {
                    #expect(abs(host.frame.width - previousSize.width) < 1)
                    #expect(abs(host.frame.height - previousSize.height) < 1)
                }
                previousSize = host.frame.size
            }
            #expect(host.frame.width.isFinite && host.frame.height.isFinite)
            #expect(abs(host.frame.width - size.width) < 1)
            // Native searchable toolbars can consume height on their first layout pass.
            #expect(host.frame.height >= window.contentLayoutRect.height - 1)
            #expect(host.frame.height >= size.height - 64)
            if let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
                let folder = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let png = try #require(Snapshotter.capture(window))
                try png.write(to: folder.appending(path: "\(name)-\(Int(size.width)).png"))
            }
        }
    }
}

/// T23, second half: fewer cards and fewer rows for the same findings and the same skills.
@Suite(.sandboxedWrites)
struct FewerPlacesTests {

    private func finding(_ id: String, severity: FindingSeverity = .info, cause: String? = nil,
                         causeTitle: String? = nil, reclaim: Int64? = nil) -> DoctorFinding {
        DoctorFinding(id: id, severity: severity, category: .performance, agent: .claude, title: "T \(id)",
                      detail: "Shared detail.", evidence: [], paths: ["/p/\(id)"], fixes: [],
                      reclaimBytes: reclaim, metrics: [], cause: cause, causeTitle: causeTitle)
    }

    /// Grouping is a partition. Every total taken over the findings is the same before and after, which is
    /// what "grouping changes no number" has to mean to be checkable.
    @Test func groupingIsAPartitionThatChangesNoTotal() {
        let findings = [finding("a", severity: .high, cause: "c1", causeTitle: "Two of one cause", reclaim: 100),
                        finding("b", severity: .medium, cause: "c1", causeTitle: "Two of one cause", reclaim: 200),
                        finding("c", severity: .low, reclaim: 300)]
        let groups = DoctorFinding.grouped(findings)
        #expect(groups.count == 2)
        #expect(groups.flatMap(\.findings).map(\.id) == findings.map(\.id))   // order preserved, nothing lost
        #expect(Dictionary(grouping: groups.flatMap(\.findings), by: \.severity).mapValues(\.count)
                == Dictionary(grouping: findings, by: \.severity).mapValues(\.count))
        #expect(DoctorFinding.reclaimableBytes(of: groups.flatMap(\.findings)) == DoctorFinding.reclaimableBytes(of: findings))
        // The card takes the worst severity of its members and says they differ.
        #expect(groups[0].severity == .high)
        #expect(groups[0].severitiesDiffer)
        #expect(groups[0].title == "Two of one cause")
        // A group of one keeps the finding's own id, so an expanded card stays expanded.
        #expect(groups[1].id == "c")
        #expect(!groups[1].isGrouped)
        #expect(groups[1].title == "T c")
    }

    /// A card's identity is its first member's id whether or not it is grouped, so an expanded card survives
    /// a filter that dissolves its group.
    @Test func aCardKeepsItsIdentityWhenItsGroupFormsOrDissolves() {
        let a = finding("a", cause: "c1", causeTitle: "One cause")
        let b = finding("b", cause: "c1", causeTitle: "One cause")
        #expect(DoctorFinding.grouped([a, b]).map(\.id) == ["a"])
        #expect(DoctorFinding.grouped([a]).map(\.id) == ["a"])    // the filter left one member
    }

    /// A card headed by one agent's badge over another agent's rows asserts something none of them said.
    @Test func aGroupSpanningAgentsCarriesNoAgentBadge() {
        var claude = finding("a", cause: "c1", causeTitle: "One cause")
        var codex = finding("b", cause: "c1", causeTitle: "One cause")
        claude.agent = .claude; codex.agent = .codex
        let mixed = DoctorFinding.grouped([claude, codex])
        #expect(mixed.count == 1)
        #expect(mixed[0].agent == nil)
        var alsoClaude = codex; alsoClaude.agent = .claude
        #expect(DoctorFinding.grouped([claude, alsoClaude])[0].agent == .claude)
    }

    /// A card's headline carries no count: the Doctor filters before it groups, so a number baked at scan
    /// time would contradict the rows the card is showing. The chip counts what is there.
    @Test func aGroupHeadlineDoesNotCountRowsItMayNotBeShowing() {
        let a = finding("a", cause: "c1", causeTitle: "HTTP MCP servers have not been benched")
        let b = finding("b", cause: "c1", causeTitle: "HTTP MCP servers have not been benched")
        let group = DoctorFinding.grouped([a, b])[0]
        #expect(group.title == "HTTP MCP servers have not been benched")
        #expect(!group.title.contains("2"))
        #expect(group.findings.count == 2)
    }

    @Test func aFindingWithNoCauseIsAlwaysItsOwnCard() {
        let findings = (0..<4).map { finding("f\($0)") }
        let groups = DoctorFinding.grouped(findings)
        #expect(groups.count == 4)
        #expect(groups.allSatisfy { !$0.isGrouped })
        #expect(DoctorFinding.grouped([]).isEmpty)
    }

    /// Agents with no sessions become one line naming every one of them. Nothing is dropped: they are all
    /// still in the Agents section, and the line says so.
    @Test func quietAgentsCollapseToOneLineThatNamesThem() {
        func status(_ kind: AgentKind, installed: Bool) -> AgentStatus {
            AgentStatus(kind: kind, homeExists: installed, cliPath: nil, version: installed ? "1.0" : nil,
                        homePath: "/fixture", dataSizeBytes: 0, lastActivity: nil)
        }
        let quiet = [status(.cursor, installed: true), status(.antigravity, installed: true), status(.opencode, installed: true)]
        let absent = [status(.copilot, installed: false)]
        let both = AgentStripCopy.line(quiet: quiet, absent: absent)
        #expect(both == "Also installed: Cursor, Antigravity, OpenCode · no indexed sessions · Not installed: Copilot")
        #expect(AgentStripCopy.line(quiet: quiet, absent: []) == "Also installed: Cursor, Antigravity, OpenCode · no indexed sessions")
        #expect(AgentStripCopy.line(quiet: [], absent: absent) == "Not installed: Copilot")
        #expect(AgentStripCopy.line(quiet: [], absent: []) == nil)
    }

    private func skill(_ name: String, path: String, hash: String, agent: AgentKind, usage: Int = 0) -> SkillRecord {
        SkillRecord(agent: agent, scope: .user, visibleTo: [agent], projectPath: nil, pluginId: nil, name: name,
                    directoryName: name, description: "d", whenToUse: nil, path: path, skillFilePath: path + "/SKILL.md",
                    directoryBytes: 0, fileCount: 1, skillFileBytes: 0, bodyTokensEstimate: 0,
                    descriptionTokensEstimate: 0, frontmatter: [:], disableModelInvocation: false,
                    userInvocable: true, allowedTools: [], model: nil, contextMode: nil, paths: [],
                    scriptFiles: [], binaryFiles: [], isSymlink: false, symlinkTarget: nil, isGitRepo: false,
                    gitRemote: nil, hasHashManifest: false, contentHash: hash, modified: nil,
                    usageCount: usage, lastUsed: nil, enabledState: .enabled, issues: [],
                    security: SecuritySummary(), frontmatterError: nil)
    }

    /// Two folders holding one skill are one row, badged, with the union of what can read it — and the usage
    /// counter is the maximum, never a sum, because the agent stamps one per-name figure onto every copy.
    @Test func duplicateSkillsAreOneRowAndNoCountIsDoubled() throws {
        let skills = [
            skill("lint-rules", path: "/a/lint-rules", hash: "h1", agent: .claude, usage: 49),
            skill("lint-rules", path: "/b/lint-rules", hash: "h1", agent: .codex, usage: 49),
            skill("build-check", path: "/a/build-check", hash: "h2", agent: .claude),
            skill("build-check", path: "/b/build-check", hash: "h3", agent: .codex),
            skill("solo", path: "/a/solo", hash: "h4", agent: .claude),
        ]
        let groups = SkillGrouping.group(skills)
        #expect(groups.count == 3)
        let models = try #require(groups.first { $0.primary.name == "lint-rules" })
        // The badge asserts only the count. `contentHash` is SKILL.md's bytes and nothing else, so a badge
        // reading "identical" would be an assertion about files nobody hashed; what was compared is in the
        // tooltip.
        #expect(models.badge == "×2")
        #expect(models.badgeHelp.contains("match; the other files in each folder were not compared"))
        #expect(models.usageCount == 49)                       // the maximum, not 98
        #expect(models.visibleTo == Set([AgentKind.claude, .codex]))
        #expect(models.scopeLabel == "2 folders")
        // The folders together: a row that says "2 folders" and reports one folder's bytes is unusable for
        // finding disk weight.
        #expect(models.directoryBytes == models.copies.reduce(Int64(0)) { $0 + $1.directoryBytes })
        let binary = groups.first { $0.primary.name == "build-check" }
        #expect(binary?.isDiverged == true)
        #expect(binary?.badge == "×2 · differs")
        #expect(binary?.badgeHelp.contains("SKILL.md files differ") == true)
        #expect(groups.first { $0.primary.name == "solo" }?.badge == nil)
        // Every copy is still reachable from its group.
        #expect(groups.flatMap(\.copies).count == skills.count)
    }

    /// A plugin-scoped copy is never folded into a user-scoped one — the same rule the Doctor's duplicate
    /// finding uses, so the table and the Doctor cannot disagree about what a duplicate is.
    @Test func aPluginCopyIsNeverFoldedIntoAUserSkill() {
        var plugin = skill("shared", path: "/plugins/shared", hash: "h1", agent: .claude)
        plugin.scope = .plugin
        let groups = SkillGrouping.group([skill("shared", path: "/a/shared", hash: "h1", agent: .claude), plugin])
        #expect(groups.count == 2)
        #expect(groups.allSatisfy { !$0.isDuplicated })
    }
}
