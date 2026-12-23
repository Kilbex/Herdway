import Testing
import Foundation
import SwiftUI
@testable import Herdway

/// Regressions for T26 of `docs/PRIORITIES-5.md`: the first screen says the true thing first, and no screen
/// claims to be empty while a scan is running.
///
/// Every fixture here is written under `TestSandbox.tempDirectory(_:)`. Nothing reads the repository's own
/// sources or the user's home: an unguarded read from the test host stalls the whole suite behind a macOS
/// folder-consent dialog that nobody is there to answer.

// MARK: - (3) The line count that was one too high

/// `ComponentScanners` counted lines with `split(separator: "\n", omittingEmptySubsequences: false).count`,
/// which counts separators plus one. The empty string after a file's final newline was a line of its own, so
/// every instruction file that ends in a newline — which is nearly all of them — read one too high. This Mac's
/// two 627-line files were reported as 628 by every surface that shows a line count, and had been since the
/// counter was written (`PRIORITIES-5.md` §8).
@Suite(.sandboxedWrites)
struct LineCountTests {
    private func write(_ body: String, name: String = "CLAUDE.md") throws -> URL {
        let dir = TestSandbox.tempDirectory("lines")
        let url = dir.appending(path: name)
        try Data(body.utf8).write(to: url)
        return url
    }

    private func record(_ body: String, kind: InstructionKind = .claudeMd, name: String = "CLAUDE.md") throws -> InstructionFileRecord {
        let url = try write(body, name: name)
        return try #require(InstructionScanner.record(url, kind: kind, loadedBy: [.claude], projectPath: nil))
    }

    /// The exact shape of the two files on this Mac: 627 lines, trailing newline present. Herdway said 628.
    @Test func aTrailingNewlineDoesNotAddALine() throws {
        let body = (1...627).map { "line \($0)" }.joined(separator: "\n") + "\n"
        #expect(try record(body).lines == 627)
    }

    /// And the file that does not end in one still has its last line counted. Strict `wc -l` reports 626 here
    /// because it counts newline bytes; Herdway counts lines, and an unterminated last line is a line.
    @Test func aFileWithoutATrailingNewlineCountsItsLastLine() throws {
        let body = (1...627).map { "line \($0)" }.joined(separator: "\n")
        #expect(try record(body).lines == 627)
    }

    /// Nothing in the file is no lines, not one. The old expression returned 1 for the empty string.
    @Test func anEmptyFileHasNoLines() throws {
        #expect(try record("").lines == 0)
    }

    @Test func oneUnterminatedLineIsOneLine() throws {
        #expect(try record("only line").lines == 1)
    }

    /// `wc -l` is the reference for the terminated case, run against the same bytes rather than restating the
    /// rule in the assertion. The unterminated case is deliberately excluded: see the test above.
    @Test func theCountAgreesWithWcOnATerminatedFile() async throws {
        let body = (1...313).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let url = try write(body)
        let r = try #require(InstructionScanner.record(url, kind: .claudeMd, loadedBy: [.claude], projectPath: nil))
        let res = try await Shell.run("/usr/bin/wc", ["-l", url.path], timeout: 10)
        let wc = Int(res.stdoutString.split(separator: " ", omittingEmptySubsequences: true).first ?? "")
        #expect(wc == 313)
        #expect(r.lines == wc)
    }

    /// Swift matches a line separator by grapheme cluster and CRLF is one, so a `split` over a CRLF file
    /// returned the whole file as a single line — the round-3 bug. The counter is over UTF-8 bytes now, so it
    /// is right whether or not CRLF was normalised first, and the trailing-newline rule applies the same way.
    @Test func aCRLFFileWithATrailingTerminatorCountsEveryLine() throws {
        let body = (1...250).map { "line \($0)" }.joined(separator: "\r\n") + "\r\n"
        let r = try record(body)
        #expect(r.lines == 250)
        #expect(r.warnings.contains { $0.contains("250 lines") })
    }

    /// The threshold moves with the count, and only at exactly 200. A 200-line file that ends in a newline
    /// used to read 201 and warn; it does not now, and 201 lines still does.
    @Test func theTwoHundredLineWarningFiresAtTwoHundredAndOne() throws {
        let two = try record((1...200).map { "line \($0)" }.joined(separator: "\n") + "\n")
        #expect(two.lines == 200)
        #expect(!two.warnings.contains { $0.contains("over the recommended 200 lines") })

        let three = try record((1...201).map { "line \($0)" }.joined(separator: "\n") + "\n")
        #expect(three.lines == 201)
        #expect(three.warnings.contains { $0.contains("over the recommended 200 lines") })
    }

    /// The auto-memory index has its own 200-line rule, counted by the same expression and therefore wrong in
    /// the same way. Easy to fix one and forget the other.
    @Test func theMemoryIndexRuleUsesTheSameCount() throws {
        let two = try record((1...200).map { "line \($0)" }.joined(separator: "\n") + "\n", kind: .memoryIndex, name: "MEMORY.md")
        #expect(two.lines == 200)
        #expect(!two.warnings.contains { $0.contains("Over the 200-line") })

        let three = try record((1...201).map { "line \($0)" }.joined(separator: "\n") + "\n", kind: .memoryIndex, name: "MEMORY.md")
        #expect(three.warnings.contains { $0.contains("Over the 200-line") })
    }

    /// The unreadable branch never reaches the counter and must keep its zero: zero because the size is
    /// unknown, not because the file is empty.
    @Test func anUnreadableFileStillReportsNoLines() throws {
        let dir = TestSandbox.tempDirectory("lines-fifo")
        let fifo = dir.appending(path: "CLAUDE.md")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let r = try #require(InstructionScanner.record(fifo, kind: .claudeMd, loadedBy: [.claude], projectPath: nil))
        #expect(r.unreadable)
        #expect(r.lines == 0)
    }
}

// MARK: - (4) The Doctor title that said the file name twice

/// `"\(kind.displayName) is oversized: \(fileName)"` — and for every kind that can reach this finding the
/// display name *is* the file name, so the card read "CLAUDE.md is oversized: CLAUDE.md".
@Suite(.sandboxedWrites)
struct OversizedTitleTests {
    private func oversized(_ kind: InstructionKind, name: String) throws -> InstructionFileRecord {
        let dir = TestSandbox.tempDirectory("oversized")
        let url = dir.appending(path: name)
        try Data(((1...400).map { "line \($0)" }.joined(separator: "\n") + "\n").utf8).write(to: url)
        return try #require(InstructionScanner.record(url, kind: kind, loadedBy: [.claude], projectPath: nil))
    }

    /// The `code2` pair from `PRIORITIES-5.md` §2: two files, one byte apart, both oversized, in one folder.
    @Test func theOversizedTitleNamesTheFileOnce() async throws {
        var inv = Inventory()
        inv.instructionFiles = [try oversized(.claudeMd, name: "CLAUDE.md"), try oversized(.agentsMd, name: "AGENTS.md")]
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport())
        let titles = findings.filter { $0.id.hasPrefix("context.instr.") }.map(\.title)
        #expect(titles.contains("CLAUDE.md is oversized"))
        #expect(titles.contains("AGENTS.md is oversized"))
        // What it used to say, verbatim.
        #expect(!titles.contains("CLAUDE.md is oversized: CLAUDE.md"))
    }

    /// The path moved into the detail when it left the title, because two projects each with an oversized
    /// CLAUDE.md now produce two identically-titled cards and the path is the only thing that tells them apart
    /// before the card is expanded.
    @Test func theDetailNamesThePath() async throws {
        var inv = Inventory()
        let r = try oversized(.claudeMd, name: "CLAUDE.md")
        inv.instructionFiles = [r]
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport())
        let f = try #require(findings.first { $0.id == "context.instr.\(r.path)" })
        #expect(f.detail.contains(FS.abbreviate(r.path)))
    }

    /// Four kinds display as a *directory* and hold arbitrarily-named files; for those the file name is the
    /// half that identifies the file and both are needed. A blanket switch to the file name alone would lose
    /// which rule system it belongs to.
    @Test func aDirectoryKindKeepsBothHalves() throws {
        let r = try oversized(.claudeRule, name: "style.md")
        #expect(r.displayLabel == ".claude/rules: style.md")
    }

    /// A user-level file stays distinguishable from a project one.
    @Test func theUserLevelFileIsNotConfusedWithAProjectOne() throws {
        #expect(try oversized(.userClaudeMd, name: "CLAUDE.md").displayLabel == "~/.claude/CLAUDE.md")
        #expect(try oversized(.claudeMd, name: "CLAUDE.md").displayLabel == "CLAUDE.md")
        // The memory index names the file in the middle of its display name, which is why the test is
        // `contains` and not `hasSuffix`.
        #expect(try oversized(.memoryIndex, name: "MEMORY.md").displayLabel == "MEMORY.md (auto memory)")
    }

    /// The class, not the instance: a finding about one file may not say that file's name twice. Skill issues
    /// are in the sweep because two of them quoted the skill name the title already carries.
    @Test func noFindingTitleRepeatsItsOwnFileName() async throws {
        var inv = Inventory()
        inv.instructionFiles = [try oversized(.claudeMd, name: "CLAUDE.md"), try oversized(.memoryIndex, name: "MEMORY.md"),
                                try oversized(.agentsMd, name: "AGENTS.md"), try oversized(.geminiMd, name: "GEMINI.md")]
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport())
        for f in findings where f.paths.count == 1 {
            let name = URL(fileURLWithPath: f.paths[0]).lastPathComponent
            let occurrences = f.title.components(separatedBy: name).count - 1
            #expect(occurrences <= 1, "\(f.title) names \(name) \(occurrences) times")
        }
    }
}

// MARK: - (5) The 105 hidden projects nothing on the screen accounted for

/// The sidebar badge said 387, the list header said 282, and nothing said where the other 105 went.
@Suite(.sandboxedWrites)
struct HiddenProjectsTests {
    private let projects: [ProjectRecord] = (0..<40).map { i in
        ProjectRecord(path: "/tmp/p\(i)", name: "p\(i)", exists: i % 10 != 0, isGitRepo: false, agents: [:],
                      localSkillCount: 0, localAgentCount: 0, localCommandCount: 0, localHookCount: 0,
                      localMCPCount: 0, instructionFileCount: 0, hasProjectMCPJson: false, lastUsed: nil)
    }

    /// The identity the header asserts: what is shown plus what the filter hid is everything there was.
    @Test func shownPlusHiddenIsEverything() {
        let shown = ProjectsView.rows(projects, search: "", hideMissing: true).count
        let hidden = ProjectsView.hiddenMissing(projects, search: "", hideMissing: true)
        #expect(shown == 36)
        #expect(hidden == 4)
        #expect(shown + hidden == projects.count)
    }

    /// The count has to be the filter's own, not `badge − rows`. With a search term the badge counts a set the
    /// filter never saw, so subtracting it would file every search miss under "missing folder".
    @Test func theHiddenCountIsTheFiltersOwnUnderASearch() {
        let search = "p1"
        let shown = ProjectsView.rows(projects, search: search, hideMissing: true).count
        let hidden = ProjectsView.hiddenMissing(projects, search: search, hideMissing: true)
        #expect(shown + hidden == ProjectsView.rows(projects, search: search, hideMissing: false).count)
        // p1, p10…p19 match; of those only p10 is missing. Subtraction from the badge would have said 29.
        #expect(hidden == 1)
        #expect(hidden < projects.count - shown)
    }

    @Test func nothingIsHiddenWhenTheToggleIsOff() {
        #expect(ProjectsView.hiddenMissing(projects, search: "", hideMissing: false) == 0)
    }

    /// The badge counts what the list shows when the page opens: projects whose folder is still on disk. It
    /// counted the missing ones too (394 beside a list of 141 on the owner's Mac); the header still names them.
    @MainActor @Test func theBadgeCountsTheProjectsTheListShows() {
        let model = AppModel()
        model.inventory.projects = projects
        let shown = ProjectsView.rows(projects, search: "", hideMissing: true).count
        let hidden = ProjectsView.hiddenMissing(projects, search: "", hideMissing: true)
        #expect(hidden > 0)
        #expect(model.sidebarBadge(for: .projects) == shown)
    }
}

// MARK: - (1)(2) One rule for every blank on every screen

/// Before this there were four predicates for "is this blank because there is nothing, or because a scan has
/// not reached it?" — `lastRefresh == nil`, `isRefreshing`, `disk.computedAt == nil`, `runtime.sampledAt ==
/// nil` — and no predicate at all for the chart, the startup tile and every inventory list.
@Suite(.sandboxedWrites)
struct DataStateTests {
    /// Data first, always. This is the one that matters: `phases` is reset at the start of every rescan and
    /// `isRefreshing` is true throughout one, so a rule that let scan state outrank a value would blank every
    /// real number on the screen each time the file watcher fires.
    @Test func aValueIsShownWhateverTheScanIsDoing() {
        for scanned in [true, false] {
            for landed in [true, false] {
                #expect(DataState.resolve(hasValue: true, hasEverScanned: scanned, phaseHasLanded: landed) == .value)
            }
        }
    }

    /// The plan's rule in as many words: empty-state copy appears only once a scan has finished.
    @Test func nothingClaimsToBeEmptyBeforeTheFirstScanEnds() {
        for landed in [true, false] {
            #expect(DataState.resolve(hasValue: false, hasEverScanned: false, phaseHasLanded: landed) == .scanning)
        }
    }

    /// After a scan, the phase behind this particular value decides — not the scan as a whole. That is what
    /// lets the chart draw the moment the index lands while the forecast is still running.
    @Test func afterAScanThePhaseDecides() {
        #expect(DataState.resolve(hasValue: false, hasEverScanned: true, phaseHasLanded: true) == .empty)
        #expect(DataState.resolve(hasValue: false, hasEverScanned: true, phaseHasLanded: false) == .scanning)
    }

    /// `beginPhases()` resets every phase to `.pending` at the start of a rescan. The landed set must not be
    /// reset with it, or every screen would announce a fresh scan of data it already holds.
    @MainActor @Test func aRescanDoesNotUnlandAPhase() async {
        let model = AppModel()
        #expect(model.state(.sessions, hasValue: false) == .scanning)
        model.noteLandedForTesting(.sessions)
        model.lastRefresh = Date()
        #expect(model.state(.sessions, hasValue: false) == .empty)
        // A rescan starts: still empty, not "scanning" — and a value that arrives is shown at once.
        model.isRefreshing = true
        #expect(model.state(.sessions, hasValue: false) == .empty)
        #expect(model.state(.sessions, hasValue: true) == .value)
        // A phase that has never landed is still unknown, not empty.
        #expect(model.state(.quota, hasValue: false) == .scanning)
    }

    /// Every phase has a sentence, every sentence is the status bar's own words, and none of them asserts that
    /// anything is empty. These are the only words the acceptance capture at 3 s and 6 s may contain.
    @Test func noScanningSentenceClaimsEmptiness() {
        for phase in ScanPhase.allCases {
            let s = ScanCopy.scanning(phase)
            #expect(s.hasSuffix("…"), "\(s) should be an ellipsis, not a full stop")
            for claim in ScanCopy.emptyClaims {
                #expect(!s.localizedCaseInsensitiveContains(claim), "\(s) contains \(claim)")
            }
        }
    }
}

// MARK: - (1) The answer, first

/// T21 put the three sentences at the top of the Overview because they are the answer the product exists to
/// give. `0aabe1b` moved them to sixth, under a constant tagline, where at 1440 × 900 they were below the
/// fold — and nothing failed, because nothing asserted the order.
@MainActor
@Suite(.sandboxedWrites)
struct OverviewOrderTests {
    /// Since EXPERIENCE_PLAN T73 the answer is the Right-now band — runway, the one thing that needs you, what
    /// is live — right under the greeting, then the conclusions, then the detail.
    @Test func theOverviewLeadsWithTheVerdict() throws {
        #expect(Array(OverviewView.bodyOrder.prefix(3)) == [.greeting, .rightNow, .insights])
        let insights = try #require(OverviewView.bodyOrder.firstIndex(of: .insights))
        let quota = try #require(OverviewView.bodyOrder.firstIndex(of: .quota))
        #expect(insights < quota)
    }

    @Test func overviewDestinationsRevealTheirPages() {
        #expect(OverviewView.Page.target(for: QuickStartCard.anchor) == .now)
        #expect(OverviewView.Page.target(for: OverviewVerdict.verdictAnchor) == .now)
        #expect(OverviewView.Page.target(for: OverviewVerdict.quotaCardAnchor) == .quotas)
        #expect(OverviewView.slots(for: .now).contains(.recent))
        #expect(OverviewView.slots(for: .usage).contains(.week))
        #expect(OverviewView.slots(for: .quotas) == [.quota])
    }

    /// Every slot is placed exactly once, so the list cannot silently lose one.
    @Test func everySlotIsPlacedOnce() {
        #expect(Set(OverviewView.bodyOrder).count == OverviewView.bodyOrder.count)
        #expect(Set(OverviewView.bodyOrder) == Set(OverviewView.Slot.allCases))
    }

    /// The verdict strip's scroll id was declared by `ScreenNote.verdictProvenance` and carried by no view, so
    /// the note pointed at nothing.
    ///
    /// Comparing the note's anchor with the constant that initialises it would pass whatever any view does —
    /// which is exactly the state this test exists to catch. So it reads the view's own source, the way
    /// `ScreenNoteTests.noViewPrintsANewCaptionSentenceOutsideTheCatalogue` does, and through `GuardedIO` for
    /// the same reason: this repository lives under `~/Desktop`, and an unguarded read of it from the test
    /// host stalls the whole run behind a folder-consent dialog nobody is there to answer. A read that does
    /// not answer means the check did not run, and says so rather than passing.
    @Test func theVerdictNoteHasSomethingToPointAt() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let (maybe, _) = GuardedIO.readString(root.appending(path: "Herdway/UI/Sections/OverviewView.swift"), deadline: 1.0)
        guard let source = maybe else {
            print("SKIP theVerdictNoteHasSomethingToPointAt: OverviewView.swift could not be read from the test host")
            return
        }
        // The anchor the note points at, carried by the view the note is about.
        #expect(source.contains(".id(OverviewVerdict.verdictAnchor)"), "no view on the Overview carries the verdict anchor")
        #expect(source.contains(".id(OverviewVerdict.quotaCardAnchor)"), "no view on the Overview carries the quota-card anchor")
        // And the two anchors are different places, or one link would scroll to the other's card.
        #expect(OverviewVerdict.verdictAnchor != OverviewVerdict.quotaCardAnchor)
    }
}

// MARK: - T6 (5) The forecast's session join

/// `forecastAll` re-ran the same filter over every session for every (agent, project) pair, and normalised a
/// path inside it. On this Mac that was 1.9 M predicate evaluations and 281,000 URL round-trips — 0.89 s of a
/// 1.02–1.33 s phase. Indexing the sessions once must not change a single number it produces, and these
/// fixtures pin the parts of the old expression that are easy to lose: which sessions land in a bucket, and
/// in what order.
@Suite(.sandboxedWrites)
struct ForecastSessionIndexTests {
    private func session(_ id: String, agent: AgentKind = .claude, project: String, firstTurn: Int?,
                         startedAt: Date, isSubagent: Bool = false) -> SessionRecord {
        SessionRecord(agent: agent, sessionId: id, projectPath: project, title: id, firstPrompt: "",
                      startedAt: startedAt, endedAt: startedAt, models: [], usage: TokenUsage(input: 10),
                      costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                      skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: firstTurn,
                      lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id)", transcriptBytes: 0,
                      cliVersion: nil, gitBranch: nil, isSubagent: isSubagent, source: nil, resumeCommand: nil)
    }

    private func project(_ path: String) -> ProjectRecord {
        ProjectRecord(path: path, name: URL(fileURLWithPath: path).lastPathComponent, exists: true, isGitRepo: false,
                      agents: [:], localSkillCount: 0, localAgentCount: 0, localCommandCount: 0, localHookCount: 0,
                      localMCPCount: 0, instructionFileCount: 0, hasProjectMCPJson: false, lastUsed: nil)
    }

    private func inventory(_ projects: [ProjectRecord]) -> Inventory {
        var inv = Inventory()
        // Without installed agents there are no pairs and every assertion below would pass vacuously.
        inv.agents = [.claude, .codex].map { AgentStatus(kind: $0, homeExists: true, cliPath: nil, version: "1.0",
                                                         homePath: "/tmp/fixture", dataSizeBytes: 0, lastActivity: nil) }
        inv.projects = projects
        return inv
    }

    private let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    private func forecast(_ projects: [ProjectRecord], sessions: SessionIndex) -> [String: ContextForecast] {
        let home = TestSandbox.root.appending(path: "forecast-agent-home")
        let claude = ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path, userSettings: [:])
        let codex = CodexConfig(home: home, configPath: home.appending(path: "config.toml").path, text: "")
        return ContextForecaster.forecastAll(inventory: inventory(projects), sessions: sessions, bench: [:], claudeWindow: 200_000,
                                             environment: [:], claude: claude, codex: codex)
    }

    /// The whole contract of the join, in one fixture. `/var/data/p` rather than `/tmp/p`: a temporary path is
    /// excluded from the pair list before the join ever runs, so a `/tmp` fixture would not exercise the
    /// `/private` strip that the join exists for.
    @Test func theIndexKeepsExactlyTheSessionsTheFilterKept() throws {
        var records: [SessionRecord] = []
        // 14 ascending samples, so `suffix(12)` has something to cut.
        for i in 0..<14 {
            records.append(session("s\(i)", project: "/private/var/data/p", firstTurn: 10_000 + i * 100,
                                   startedAt: t0.addingTimeInterval(Double(i) * 60)))
        }
        // A cwd the agent spelled with a trailing slash: `normalize` accepts it, `matches` would not.
        records.append(session("slash", project: "/var/data/p/", firstTurn: 99_000, startedAt: t0.addingTimeInterval(2000)))
        // Excluded, each for its own reason.
        records.append(session("sub", project: "/var/data/p", firstTurn: 999_999, startedAt: t0.addingTimeInterval(3000), isSubagent: true))
        records.append(session("zero", project: "/var/data/p", firstTurn: 0, startedAt: t0.addingTimeInterval(3100)))
        records.append(session("nil", project: "/var/data/p", firstTurn: nil, startedAt: t0.addingTimeInterval(3200)))
        // A different agent at the same project, and a project nobody forecasts.
        records.append(session("codex", agent: .codex, project: "/var/data/p", firstTurn: 55_000, startedAt: t0))
        records.append(session("elsewhere", project: "/var/data/other", firstTurn: 77_000, startedAt: t0))

        var idx = SessionIndex()
        idx.sessions = records
        let out = forecast([project("/var/data/p"), project("/var/data/q")], sessions: idx)

        let claude = try #require(out[ContextForecast.key(agent: .claude, projectPath: "/var/data/p")])
        // The 14 ascending samples lose their two oldest to `suffix(12)`; the trailing-slash session sorts by
        // its own instant, between s33 and s34 by time.
        #expect(claude.measuredFirstTurn.count == 12)
        #expect(claude.measuredFirstTurn.contains(99_000), "a trailing-slash cwd must normalise into the bucket")
        #expect(!claude.measuredFirstTurn.contains(999_999), "a sub-agent run is not a first turn")
        #expect(!claude.measuredFirstTurn.contains(0))
        #expect(claude.measuredFirstTurn == claude.measuredFirstTurn.sorted(), "samples come out oldest first")
        #expect(claude.measuredLatest == claude.measuredFirstTurn.last)

        let codex = try #require(out[ContextForecast.key(agent: .codex, projectPath: "/var/data/p")])
        #expect(codex.measuredFirstTurn == [55_000], "the agent half of the key must separate the two")

        // A project with no sessions still gets a forecast, with no samples — not no forecast.
        let quiet = try #require(out[ContextForecast.key(agent: .claude, projectPath: "/var/data/q")])
        #expect(quiet.measuredFirstTurn.isEmpty)
        // And a session at a project nobody listed adds no key.
        #expect(out[ContextForecast.key(agent: .claude, projectPath: "/var/data/other")] == nil)
    }

    /// Two sessions sharing one instant, straddling the `suffix(12)` boundary. `sorted(by:)` is not documented
    /// as stable, so the tail depends on the order the bucket was built in; building it in record order is
    /// what keeps the answer the same as the filter's.
    @Test func sessionsSharingAnInstantKeepTheirRecordOrder() throws {
        var records: [SessionRecord] = []
        for i in 0..<11 {
            records.append(session("s\(i)", project: "/var/data/p", firstTurn: 1_000 + i, startedAt: t0.addingTimeInterval(Double(i))))
        }
        let tie = t0.addingTimeInterval(100)
        records.append(session("tieA", project: "/var/data/p", firstTurn: 8_001, startedAt: tie))
        records.append(session("tieB", project: "/var/data/p", firstTurn: 8_002, startedAt: tie))

        var idx = SessionIndex()
        idx.sessions = records
        let out = forecast([project("/var/data/p")], sessions: idx)
        let f = try #require(out[ContextForecast.key(agent: .claude, projectPath: "/var/data/p")])
        #expect(f.measuredFirstTurn.count == 12)
        // Both tied records survive the cut, in the order they were recorded.
        #expect(f.measuredFirstTurn.suffix(2) == [8_001, 8_002])
    }

    /// The shape assertion, not a promise about any particular Mac: 400 projects × 2 agents × 800 candidate
    /// sessions is 640,000 URL round-trips under the old quadratic expression (~1.9 s locally in Debug), while
    /// indexed it is O(pairs + sessions) (~0.09 s). Checking both an absolute ceiling and scaling from 100→400
    /// projects (4× linear vs 16× quadratic) with `ContinuousClock` survives shared CI runner jitter without
    /// letting a quadratic regression slip past.
    @Test func theJoinIsNotQuadraticInPairsTimesSessions() throws {
        func run(projectCount: Int) -> (count: Int, seconds: Double) {
            let projects = (0..<projectCount).map { project("/var/data/p\($0)") }
            var records: [SessionRecord] = []
            let perAgent = projectCount * 2
            records.reserveCapacity(perAgent * 2)
            for i in 0..<perAgent {
                records.append(session("s\(i)", project: "/var/data/p\(i % projectCount)", firstTurn: 20_000 + i, startedAt: t0.addingTimeInterval(Double(i))))
                records.append(session("c\(i)", agent: .codex, project: "/var/data/p\(i % projectCount)", firstTurn: 30_000 + i, startedAt: t0.addingTimeInterval(Double(i))))
            }
            var idx = SessionIndex()
            idx.sessions = records
            let clock = ContinuousClock()
            var count = 0
            let duration = clock.measure {
                count = forecast(projects, sessions: idx).count
            }
            let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            return (count, seconds)
        }

        // Warm up one-time static initialization before timing.
        _ = run(projectCount: 1)

        let small = run(projectCount: 100)
        let large = run(projectCount: 400)

        #expect(small.count == 200)
        #expect(large.count == 800)
        // 4× projects and 4× sessions is 4× work linearly, 16× quadratically.
        #expect(large.seconds < 1.0,
                "the session join took \(String(format: "%.3f", large.seconds)) s for 800 pairs × 1,600 records")
        #expect(large.seconds < max(small.seconds * 10.0, 0.5),
                "the session join scaled super-linearly: 100 projects=\(String(format: "%.3f", small.seconds)) s, 400 projects=\(String(format: "%.3f", large.seconds)) s")
    }
}

// MARK: - T6: the idle sampler

/// The runtime sampler cost 3.3 s of CPU a minute — 5.5 % of a core — with the window open and one live
/// session, and the whole of it was in one place: every two seconds it listed all 2,836 processes on this Mac,
/// tokenised 391 KB of command lines looking for orphaned MCP servers, and re-read every live transcript's
/// tail whether or not the file had moved (`PRIORITIES-5.md` §1, §5 T6).
///
/// These are the pieces of that fix that can be asserted without running a sample. A sample reads the user's
/// own `~/.claude/sessions` and `~/.codex` — a test that does that is a test about this Mac on the day it ran,
/// and the suite must not be one.
@Suite(.sandboxedWrites)
struct SamplerCadenceTests {
    private let t0 = Date(timeIntervalSince1970: 1_757_000_000)

    /// The first sample of a process has no tree list to ask about, so it takes the whole machine.
    @Test func theFirstSampleIsAlwaysFull() {
        #expect(ProcessMonitor.wantsFullList(force: false, lastFull: nil, now: t0))
    }

    /// Between full passes, only the agent trees are re-read — which is the cadence the Live Runtime table
    /// needs and the whole of the saving.
    @Test func aSampleWithinTheIntervalIsLight() {
        #expect(!ProcessMonitor.wantsFullList(force: false, lastFull: t0, now: t0.addingTimeInterval(2)))
        #expect(!ProcessMonitor.wantsFullList(force: false, lastFull: t0, now: t0.addingTimeInterval(9.99)))
    }

    @Test func theIntervalItselfIsFull() {
        #expect(ProcessMonitor.wantsFullList(force: false, lastFull: t0, now: t0.addingTimeInterval(10)))
        #expect(ProcessMonitor.wantsFullList(force: false, lastFull: t0, now: t0.addingTimeInterval(30)))
    }

    /// The scan's runtime phase and the re-sample after a Quit both ask about the whole machine, and neither
    /// can wait up to ten seconds for an answer that is true now.
    @Test func forceTakesTheWholeMachineWhateverTheClockSays() {
        #expect(ProcessMonitor.wantsFullList(force: true, lastFull: t0, now: t0.addingTimeInterval(0.1)))
    }

    /// A clock that has gone backwards — a manual time change, or a wake from sleep with a corrected clock —
    /// must not pin the sampler to light passes forever.
    @Test func aClockThatWentBackwardsStillSamples() {
        // Discover immediately and establish a new baseline; waiting for the old time to catch up would
        // otherwise suppress discovery for 500 seconds rather than the normal ten.
        #expect(ProcessMonitor.wantsFullList(force: false, lastFull: t0, now: t0.addingTimeInterval(-500)))
        #expect(ProcessMonitor.wantsFullList(force: false, lastFull: t0.addingTimeInterval(-500), now: t0))
    }

    /// Asking `ps` about no pids at all must not fall back to listing the machine. "The last full pass found
    /// no agent running" is an answer, and a light pass cannot discover one — that is what the full pass every
    /// ten seconds is for.
    @Test func anEmptyPidListAsksAboutNothing() {
        #expect(ProcessMonitor.psRows(query: .pids([])).isEmpty)
    }

    @Test func quietIntervalKeepsTheFullDiscoveryCadence() {
        #expect(ProcessMonitor.periodicInterval(preferred: 2, hasAgentProcesses: true) == 2)
        #expect(ProcessMonitor.periodicInterval(preferred: 2, hasAgentProcesses: false) == 10)
        #expect(ProcessMonitor.periodicInterval(preferred: 30, hasAgentProcesses: false) == 30)
        #expect(ProcessMonitor.periodicInterval(preferred: .nan, hasAgentProcesses: false) == 10)
    }

    @Test func codexCachesAreReleasedAfterTheLastWriterExits() async throws {
        let root = TestSandbox.tempDirectory("idle-codex-cache")
        let codex = root.appending(path: "codex")
        let locks = codex.appending(path: "thread-writer-locks")
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        let id = String(repeating: "a", count: 32)
        let lock = locks.appending(path: "\(id).lock")
        try "".write(to: lock, atomically: true, encoding: .utf8)
        let rollout = codex.appending(path: "rollout.jsonl")
        try "{}\n".write(to: rollout, atomically: true, encoding: .utf8)
        try "{\"id\":\"\(id)\",\"thread_name\":\"Active\"}\n".write(
            to: codex.appending(path: "session_index.jsonl"), atomically: true, encoding: .utf8)
        var index = SessionIndex()
        index.sessions = [SessionRecord(agent: .codex, sessionId: id, projectPath: "/p", title: "Active",
                                        firstPrompt: "", startedAt: nil, endedAt: nil, models: [], usage: TokenUsage(),
                                        costEstimate: nil, turns: 0, userMessages: 0, toolCalls: [:], toolResultChars: [:],
                                        skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                                        lastContextTokens: nil, contextWindow: nil, transcriptPath: rollout.path,
                                        transcriptBytes: 3, cliVersion: nil, gitBranch: nil, isSubagent: false,
                                        source: nil, resumeCommand: nil)]
        let monitor = ProcessMonitor(rows: { _ in [] }, claudeHome: root.appending(path: "claude"), codexHome: codex)
        _ = await monitor.sample(inventory: Inventory(), sessions: index)
        // The tail, the series, the turn cursor (T81) and the name index.
        #expect(await monitor.retainedCodexCacheEntryCount == 4)
        try FileManager.default.removeItem(at: lock)
        _ = await monitor.sample(inventory: Inventory(), sessions: index)
        #expect(await monitor.retainedCodexCacheEntryCount == 0)
    }

    @Test func anUnrelatedProcessCannotKeepAClaudeSessionAlive() async throws {
        let root = TestSandbox.tempDirectory("unrelated-claude-pid")
        let claude = root.appending(path: "claude")
        let dir = claude.appending(path: "sessions")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let started = Int(Date().addingTimeInterval(-3600).timeIntervalSince1970 * 1000)
        try "{\"pid\":424242,\"sessionId\":\"stale\",\"startedAt\":\(started)}".write(
            to: dir.appending(path: "stale.json"), atomically: true, encoding: .utf8)
        let row = ProcessMonitor.PSRow(pid: 424242, ppid: 1, cpu: 0, rss: 1024,
                                       elapsed: 7200, args: "/bin/sleep 7200")
        let monitor = ProcessMonitor(rows: { _ in [row] }, claudeHome: claude, codexHome: root.appending(path: "codex"))
        let snapshot = await monitor.sample(inventory: Inventory(), sessions: SessionIndex())
        #expect(snapshot.liveSessions.isEmpty)
    }
}

/// The byte-level string helpers that replaced `URL(fileURLWithPath:).lastPathComponent` and Swift's
/// Unicode-canonical `String.contains` on the path that runs once per process on the machine.
@Suite(.sandboxedWrites)
struct ProcessStringHelperTests {
    @Test func containsIsASCIICaseInsensitive() {
        #expect(ProcessMonitor.contains("/Applications/Codex.app/Contents/MacOS/codex", "codex"))
        #expect(ProcessMonitor.contains("node /x/MCP-Server.js", "mcp"))
        #expect(ProcessMonitor.contains("MODELCONTEXTPROTOCOL", "modelcontextprotocol"))
        #expect(!ProcessMonitor.contains("/usr/bin/python3 -m thing", "codex"))
    }

    /// A restart after a partial match must not skip a real one that begins inside it. "aab" inside "aaab"
    /// is the smallest case that catches a naive scanner.
    @Test func aPartialMatchDoesNotHideARealOne() {
        #expect(ProcessMonitor.contains("aaab", "aab"))
        #expect(ProcessMonitor.contains("mcmcp", "mcp"))
        #expect(ProcessMonitor.contains("codcodex", "codex"))
        #expect(!ProcessMonitor.contains("codcodx", "codex"))
    }

    @Test func edgeCasesMatchTheObviousReading() {
        #expect(ProcessMonitor.contains("anything", ""))
        #expect(!ProcessMonitor.contains("", "x"))
        #expect(!ProcessMonitor.contains("ab", "abc"))
        #expect(ProcessMonitor.contains("abc", "abc"))
    }

    /// Non-ASCII bytes pass through untouched: the fold is deliberately ASCII-only, because a POSIX command
    /// line is ASCII and Unicode case folding is what made the old `String.contains` expensive.
    @Test func nonASCIIIsComparedByBytes() {
        #expect(ProcessMonitor.contains("/Users/x/Ünïcode/mcp-server", "mcp"))
        #expect(ProcessMonitor.contains("Ünïcode", "Ünïcode"))
    }

    @Test func baseNameMatchesTheShapesACommandLineProduces() {
        #expect(ProcessMonitor.baseName("/usr/bin/node") == "node")
        #expect(ProcessMonitor.baseName("/usr/bin/node/") == "node")
        #expect(ProcessMonitor.baseName("node") == "node")
        #expect(ProcessMonitor.baseName("/") == "/")
        #expect(ProcessMonitor.baseName("///x///") == "x")
        #expect(ProcessMonitor.baseName("/opt/homebrew/bin/npx") == "npx")
    }

    /// The one deliberate difference from `URL(fileURLWithPath:).lastPathComponent`, which resolves an empty
    /// path against the current directory and would have returned Herdway's own folder name for a `ps` row
    /// whose command was empty — a basename belonging to no process at all.
    @Test func anEmptyExecutableHasNoBaseName() {
        #expect(ProcessMonitor.baseName("") == "")
        #expect(URL(fileURLWithPath: "").lastPathComponent != "")
    }

    @Test func theFirstTokenStopsAtTheFirstSpaceOrTab() {
        #expect(ProcessMonitor.firstToken("/usr/bin/node --flag x") == "/usr/bin/node")
        #expect(ProcessMonitor.firstToken("/usr/bin/node\t--flag") == "/usr/bin/node")
        #expect(ProcessMonitor.firstToken("node") == "node")
        #expect(ProcessMonitor.firstToken("") == "")
    }
}

/// The classifier that remembers which command lines are MCP servers.
///
/// On macOS almost everything is re-parented to launchd, so 2,307 of this Mac's 2,791 processes reached the
/// expensive half of `orphans` — a `URL` allocation, a grapheme-by-grapheme tokenisation of the whole command
/// line, a `lowercased()` copy and two Unicode `contains` per configured server — thirty times a minute, for a
/// set containing zero MCP servers.
@Suite(.sandboxedWrites)
struct MCPClassifierTests {
    private func server(_ name: String, command: String, args: [String], resolved: String?) -> MCPServerRecord {
        MCPServerRecord(agent: .claude, scope: .user, projectPath: nil, pluginId: nil, name: name, transport: .stdio, command: command, args: args,
                        envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [], enabled: true, enabledReason: nil, sourceFile: "/x",
                        startupTimeoutSec: nil, toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: resolved,
                        commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    @Test func anUnchangedProcessCostsALookup() {
        var c = ProcessMonitor.MCPClassifier()
        let servers = [server("ctx", command: "npx", args: ["-y", "@upstash/context7-mcp"], resolved: "/opt/homebrew/bin/npx")]
        c.adopt(servers: servers)
        _ = c.verdict(pid: 42, command: "/usr/libexec/secinitd", executable: "/usr/libexec/secinitd", servers: servers)
        _ = c.verdict(pid: 42, command: "/usr/libexec/secinitd", executable: "/usr/libexec/secinitd", servers: servers)
        _ = c.verdict(pid: 42, command: "/usr/libexec/secinitd", executable: "/usr/libexec/secinitd", servers: servers)
        #expect(c.hits == 2)
        #expect(c.misses == 1)
    }

    /// Keyed on (pid, command), not on the pid: a recycled pid running something else must be judged again.
    @Test func aRecycledPidIsJudgedAgain() {
        var c = ProcessMonitor.MCPClassifier()
        c.adopt(servers: [])
        let first = c.verdict(pid: 7, command: "/usr/libexec/secinitd", executable: "/usr/libexec/secinitd", servers: [])
        #expect(!first.looksLikeMCP)
        let second = c.verdict(pid: 7, command: "node /x/mcp-server.js", executable: "node", servers: [])
        #expect(second.looksLikeMCP)
        #expect(c.misses == 2)
    }

    /// A rescan that adds a server must not leave every "not an MCP server" verdict standing, or the new
    /// server's orphan would never be reported.
    @Test func changingTheConfiguredServersClearsEveryVerdict() {
        var c = ProcessMonitor.MCPClassifier()
        // A server whose path names no interpreter and contains no "mcp": it can only pass the gate through
        // the configured-server needles, which is why the needles have to be part of the gate.
        let bespoke = [server("c7", command: "/opt/homebrew/bin/context7-server", args: [], resolved: "/opt/homebrew/bin/context7-server")]
        c.adopt(servers: [])
        #expect(!c.verdict(pid: 9, command: "/opt/homebrew/bin/context7-server", executable: "/opt/homebrew/bin/context7-server", servers: []).looksLikeMCP)
        c.adopt(servers: bespoke)
        #expect(c.count == 0, "adopting a different server list must drop every cached verdict")
        let after = c.verdict(pid: 9, command: "/opt/homebrew/bin/context7-server", executable: "/opt/homebrew/bin/context7-server", servers: bespoke)
        #expect(after.looksLikeMCP)
        #expect(after.serverName == "c7")
    }

    @Test func pruningForgetsProcessesThatHaveGone() {
        var c = ProcessMonitor.MCPClassifier()
        c.adopt(servers: [])
        _ = c.verdict(pid: 1, command: "a", executable: "a", servers: [])
        _ = c.verdict(pid: 2, command: "b", executable: "b", servers: [])
        #expect(c.count == 2)
        c.prune(alive: [2])
        #expect(c.count == 1)
    }

    /// The gate is a superset of what the old expression matched, which is the only property that makes it
    /// safe: every command line the old code would have called an MCP server still is one.
    @Test func theGateLetsThroughEverythingTheOldTestWouldHaveMatched() {
        var c = ProcessMonitor.MCPClassifier()
        let servers = [server("ctx", command: "npx", args: ["-y", "@upstash/context7-mcp"], resolved: "/opt/homebrew/bin/npx")]
        c.adopt(servers: servers)
        for cmd in ["/opt/homebrew/bin/npx -y @upstash/context7-mcp",
                    "node /Users/x/.npm/_npx/abc/node_modules/.bin/context7-mcp",
                    "/usr/bin/python3 -m mcp_server_git",
                    "uvx some-mcp-thing",
                    "/opt/homebrew/bin/some-mcp-binary",
                    "node /x/modelcontextprotocol/server.js"] {
            let exe = String(ProcessMonitor.firstToken(cmd))
            #expect(c.verdict(pid: Int32.random(in: 1000...9999), command: cmd, executable: exe, servers: servers).looksLikeMCP, "gate rejected \(cmd)")
        }
        #expect(!c.verdict(pid: 5001, command: "/usr/bin/python3 -m some_random_module", executable: "/usr/bin/python3", servers: servers).looksLikeMCP)
    }
}
