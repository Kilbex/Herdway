import Testing
import Foundation
@testable import Herdway

// MARK: - The coverage strip calls an agent quiet only when its store answered in full

/// Copilot CLI's database refused its read, nothing of Copilot's was indexed, and the Sessions strip filed it with
/// the agents that simply had nothing inside the window — "Cp: nothing in the window" — under an Overview that called
/// the same agent's data incomplete. `SessionCoverage.storeUnreadable` exists so the Sessions header can branch on
/// exactly that; the folder, file and date flags beside it, and a bare error count, are the same claim made smaller.
@Suite struct CoverageStripReadHealthTests {
    private var history: HistoryCoverage {
        HistoryCoverage(requestedDays: 90, agents: [], commonDays: 90, commonStart: Date(timeIntervalSince1970: 1_780_272_000))
    }

    /// One agent per way a read can fall short, each with nothing indexed, and one whose store answered and was empty.
    private var coverage: [AgentKind: SessionCoverage] {
        var claude = SessionCoverage()
        claude.errors = 2
        claude.sourceReadIncomplete = true
        var codex = SessionCoverage()
        codex.storeWindowMismatch = true
        var cursor = SessionCoverage()
        cursor.sourceListingIncomplete = true
        // An Antigravity conversation file that is not a database: an error with no flag of its own.
        var antigravity = SessionCoverage()
        antigravity.errors = 1
        var copilot = SessionCoverage()
        copilot.storeUnreadable = true
        copilot.note = "Copilot CLI's session database could not be read (database is locked)."
        return [.claude: claude, .codex: codex, .cursor: cursor, .antigravity: antigravity,
                .opencode: SessionCoverage(), .copilot: copilot]
    }

    @Test func anAgentWhoseStoreWasNotReadInFullIsNotCalledQuiet() {
        let strip = SessionCoverageCopy.strip(coverage: coverage, history: history)
        // OpenCode's store answered and held nothing inside the window: the one agent the quiet line may name.
        #expect(strip.quiet == "Oc: nothing in the window")
        #expect(!strip.quietHelp.contains("Copilot CLI"), "\(strip.quietHelp)")
        #expect(strip.agents.map(\.agent) == [.claude, .codex, .cursor, .antigravity, .copilot])
        let lines = Dictionary(uniqueKeysWithValues: strip.agents.map { ($0.agent, $0) })
        #expect(lines[.copilot]?.text == "0 indexed · store could not be read")
        #expect(lines[.copilot]?.help.contains("database is locked") == true, "the reason stays on the hover")
        #expect(lines[.codex]?.text == "0 indexed · database and rollout dates disagree")
        #expect(lines[.cursor]?.text == "0 indexed · folders could not all be listed")
        #expect(lines[.claude]?.text == "0 indexed · files could not all be read")
        #expect(lines[.claude]?.errors == 2, "the error chip still counts them")
        #expect(lines[.antigravity]?.text == "0 indexed · files could not all be read")
        #expect(lines[.antigravity]?.errors == 1)
        for line in strip.agents { #expect(!line.text.contains("\n")) }
    }

    /// With every empty store unread there is no quiet line at all, rather than one naming agents it cannot vouch for.
    @Test func noQuietLineWhenNoEmptyStoreWasReadInFull() {
        var copilot = SessionCoverage()
        copilot.storeUnreadable = true
        let strip = SessionCoverageCopy.strip(coverage: [.copilot: copilot], history: history)
        #expect(strip.quiet == nil)
        #expect(strip.agents.map(\.text) == ["0 indexed · store could not be read"])
    }
}

// MARK: - The timeline's per-bar note

/// "N requests per bar" read the first column's span and always said requests. A reset inside the first bucket closes
/// it early, so a chart of bars standing for 1, 2 and 1 requests said nothing; and a Codex thread's bars are turns, as
/// the pane's own header counts them (`TimelinePaneCopy.requests`).
@Suite struct TimelinePerBarUnitTests {
    /// `aResetInsideABucketKeepsBothSidesOfTheBarChart`'s session, in `TimelinePaneTests`.
    @Test func aResetInsideTheFirstBucketStillNamesTheBucket() {
        let t = SessionTimeline(recordID: "claude|fixture", agent: .claude, points: [
            RequestPoint(index: 1, requestKey: "r1", context: 1_000, parts: [RequestPart(kind: .baseline, tokens: 1_000)], isBaseline: true),
            RequestPoint(index: 2, requestKey: "r2", context: 400, parts: [RequestPart(kind: .baseline, tokens: 400)], isBaseline: true),
            RequestPoint(index: 3, requestKey: "r3", context: 700, parts: [RequestPart(kind: .said, tokens: 300)]),
            RequestPoint(index: 4, requestKey: "r4", context: 900, parts: [RequestPart(kind: .said, tokens: 200)]),
        ], gaps: [TimelineGap(beforeIndex: 2, cause: .unexplained, from: 1_000, to: 400)])
        let columns = TimelineColumns.build(t, limit: 2)
        #expect(columns.map(\.span) == [1, 2, 1])
        #expect(TimelinePaneCopy.perBar(columns, agent: .claude) == "2 requests per bar")
    }

    @Test func aCodexThreadsBarsAreCountedInTurns() {
        let points = (1...9).map { RequestPoint(index: $0, requestKey: "t\($0)", context: 1_000 * $0, isBaseline: $0 == 1) }
        let t = SessionTimeline(recordID: "codex|fixture", agent: .codex, points: points, hasParts: false)
        let columns = TimelineColumns.build(t, limit: 3)
        #expect(columns.map(\.span) == [3, 3, 3])
        #expect(TimelinePaneCopy.perBar(columns, agent: .codex) == "3 turns per bar")
        #expect(TimelinePaneCopy.perBar(columns, agent: .claude) == "3 requests per bar")
    }
}

// MARK: - A pinned bar is a column, not a pixel

/// The readout and the highlight map the chart's x through `TimelineColumns.nearest`, and the click stored the raw x.
/// On a bucketed session a second click on the same bar, a pixel to one side, compared 5 with 6 and pinned it again
/// instead of letting it go.
@Suite struct TimelinePinToggleTests {
    @Test func clickingABucketedBarAgainAnywhereOnItUnpinsIt() {
        let points = (1...9).map {
            RequestPoint(index: $0, requestKey: "r\($0)", context: 1_000 * $0,
                         parts: [RequestPart(kind: $0 == 1 ? .baseline : .said, tokens: 1_000)], isBaseline: $0 == 1)
        }
        let columns = TimelineColumns.build(SessionTimeline(recordID: "claude|fixture", agent: .claude, points: points), limit: 3)
        #expect(columns.map(\.x) == [3, 6, 9])
        // A click at x 5 is on the bar the readout calls #4–6, and the pin keeps naming that bar.
        let pinned = TimelineColumns.toggledPin(nil, at: 5, in: columns)
        #expect(pinned == 6)
        #expect(pinned.flatMap { TimelineColumns.nearest(to: $0, in: columns)?.x } == 6)
        // The same bar, clicked again at any of its pixels, lets go.
        for x in [5, 6, 7] { #expect(TimelineColumns.toggledPin(pinned, at: x, in: columns) == nil, "x \(x)") }
        // Another bar moves the pin to it; a click off the plot clears it, as it did.
        #expect(TimelineColumns.toggledPin(pinned, at: 8, in: columns) == 9)
        #expect(TimelineColumns.toggledPin(pinned, at: nil, in: columns) == nil)
    }
}

// MARK: - The change sheet's header counts what would change

/// With no finding to quote, the sheet's header counted every planned file — and the planner keeps a file it would
/// leave byte for byte as it is (`anEquivalentRuleAlreadyThereChangesNothing`), so "1 file would change" stood over
/// "Nothing would change". The disclosure beside it printed "1 known project folders".
@Suite(.sandboxedWrites)
struct ChangePreviewSummaryTests {
    @Test func aPlanThatChangesNothingSaysSoInItsHeader() throws {
        let file = TestSandbox.tempDirectory("ui-noop-rule").appending(path: ".claude/settings.local.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\n  \"permissions\": {\n    \"allow\": [\n      \"Bash(npm test:*)\"\n    ]\n  }\n}\n".utf8).write(to: file)
        let plan = try FixPlanner.plan(FixAction(label: "Allow `npm test *` in this project",
                                                 kind: .claudePermissionAllow(settingsFile: file.path, rule: "Bash(npm test *)")),
                                       finding: nil)
        try #require(plan.changesNothing && plan.files.count == 1, "the planner keeps the unchanged file")
        #expect(ChangePreviewSheet.summaryLine(plan) == "No change")
        // Counted from the files whose bytes move: a second, changing file is one file, not two.
        var mixed = plan
        mixed.files.append(FixPlan.FileChange(path: "/fixture/other.json", before: "{}\n", after: "{\"a\": 1}\n", validation: .json))
        #expect(ChangePreviewSheet.summaryLine(mixed) == "1 file would change")
    }

    /// A Trash item already gone and a process no longer running are the same case as an unchanged file.
    @Test func aTrashItemAlreadyGoneOrAProcessAlreadyStoppedIsNotCounted() {
        var trash = FixPlan(fix: FixAction(label: "Move to Trash", kind: .trash(path: "/fixture/gone")),
                            trash: [FixPlan.TrashItem(path: "/fixture/gone", bytes: 0, isDirectory: false, exists: false)],
                            effect: "", recovery: .finder)
        #expect(trash.changesNothing)
        #expect(ChangePreviewSheet.summaryLine(trash) == "No change")
        trash.trash.append(FixPlan.TrashItem(path: "/fixture/here", bytes: 2_048, isDirectory: false, exists: true))
        #expect(ChangePreviewSheet.summaryLine(trash) == "1 item · \(Format.bytes(2_048)) to the Trash")
        let stopped = FixPlan(fix: FixAction(label: "Stop", kind: .terminateProcess(pid: 4_242, command: "node")),
                              processes: [FixPlan.ProcessItem(pid: 4_242, command: "node", running: false)],
                              effect: "", recovery: .none("Fixture."))
        #expect(ChangePreviewSheet.summaryLine(stopped) == "No change")
    }

    @Test func oneKnownProjectFolderIsCountedInTheSingular() {
        #expect(ChangePreviewSheet.projectsInScope(1) == "1 known project folder in scope")
        #expect(ChangePreviewSheet.projectsInScope(3) == "3 known project folders in scope")
    }
}

// MARK: - The skill inspector says it is still reviewing, and SKILL.md does not wait for it

/// The Security tab said "No patterns matched." from the moment a skill was selected, while `SecurityScanner.scan` —
/// up to `SecurityScanner.scanBudget`, 15 s — was still walking the folder; and SKILL.md was read in the same detached
/// task as that walk, so its tab stayed blank for as long.
@MainActor
@Suite(.sandboxedWrites, .serialized)
struct SkillInspectorLoadTests {
    @MainActor final class Arrivals {
        var order: [String] = []
        var text = ""
        var files: [String] = []
    }

    /// Held by the test, released once it has looked: the review's stand-in blocks on it.
    final class Gate: @unchecked Sendable {
        let semaphore = DispatchSemaphore(value: 0)
    }

    @Test func skillMdAndItsFilesArriveWhileTheReviewIsStillRunning() async throws {
        let dir = TestSandbox.tempDirectory("ui-skill-load").appending(path: "review")
        try FileManager.default.createDirectory(at: dir.appending(path: "scripts"), withIntermediateDirectories: true)
        let body = "---\nname: review\ndescription: Review a patch.\n---\nInspect the changes.\n"
        try body.write(to: dir.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        try "#!/bin/sh\necho ok\n".write(to: dir.appending(path: "scripts/run.sh"), atomically: true, encoding: .utf8)

        let gate = Gate(), arrivals = Arrivals()
        let loading = Task { @MainActor in
            await SkillInspector.load(file: dir.appending(path: "SKILL.md").path, dir: dir.path,
                                      review: { _ in gate.semaphore.wait(); return [] }) { loaded in
                switch loaded {
                case .text(let text): arrivals.order.append("text"); arrivals.text = text
                case .files(let files, _): arrivals.order.append("files"); arrivals.files = files
                case .findings: arrivals.order.append("findings")
                }
            }
        }
        // Nothing between here and the release may throw: a test that left early would leave the review blocked.
        let deadline = Date().addingTimeInterval(3)
        while arrivals.order.count < 2, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(arrivals.order == ["text", "files"], "SKILL.md and the file list waited for the security review")
        #expect(arrivals.text == body)
        #expect(arrivals.files == ["SKILL.md", "scripts/run.sh"])
        gate.semaphore.signal()
        await loading.value
        #expect(arrivals.order == ["text", "files", "findings"])
    }

    @Test func theSecurityTabDoesNotCallASkillCleanBeforeItsReviewHasRun() {
        let pending = SkillInspector.securityStatus(nil)
        #expect(pending != nil && pending != "No patterns matched.", "\(pending ?? "nil")")
        #expect(SkillInspector.securityStatus([]) == "No patterns matched.")
        let finding = SecurityFinding(severity: .high, rule: "destructive.rm", title: "Recursive delete of a broad path",
                                      file: "/fixture/run.sh", line: 2, excerpt: "rm -rf ~")
        #expect(SkillInspector.securityStatus([finding]) == nil)
    }
}

// MARK: - The calendar's Return and Space are the context stack's

/// The calendar had its own copy of `herdwayActivateKeys`, without the guards the shared one has: `onKeyPress(.return)`
/// with no phases or modifiers — the code that flipped the context stack's filter with each repeat of a held Return and
/// on ⌥↩ (review, 2026-10-04). A source lint, in the shape `InterfaceSweepTests` uses, because no test here can deliver
/// a hardware key press to a focused SwiftUI view.
@Suite struct CalendarActivateKeysLintTests {
    @Test func theCalendarTakesReturnAndSpaceThroughTheSharedModifier() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Herdway/UI/Components/ActivityCalendarView.swift")
        let (maybe, _) = GuardedIO.readString(file, deadline: 1.0)
        guard let text = maybe else {
            print("SKIP theCalendarTakesReturnAndSpaceThroughTheSharedModifier: ActivityCalendarView.swift could not be read from the test host")
            return
        }
        // Comments are dropped first: the lines that record this defect name the calls it forbids.
        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        #expect(code.contains(".herdwayActivateKeys(activate: onActivate)"))
        #expect(!code.contains(".onKeyPress("), "a key handler of the calendar's own, beside the shared one")
        #expect(!code.contains("addLocalMonitorForEvents"), "a key monitor of the calendar's own")
    }
}

// MARK: - A chip counts what it would list under the exact list the table is cut to

/// Opened on the Doctor's "Open those sessions", the table lists only those sessions, and a chip chosen there lists only
/// those of them it matches; its count was of every session it matched, so the number beside the chip and the rows it
/// gave disagreed.
@Suite struct ChipCountExactListTests {
    private func record(_ id: String) -> SessionRecord {
        SessionRecord(agent: .claude, sessionId: id, projectPath: "/p", title: id, firstPrompt: "", startedAt: Date(timeIntervalSince1970: 1_780_000_000),
                      endedAt: Date(timeIntervalSince1970: 1_780_000_060), models: ["claude-opus-5-5"], usage: TokenUsage(input: 10), costEstimate: nil,
                      turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                      firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id).jsonl", transcriptBytes: 1_000,
                      cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
    }

    @Test func theCountIsOfTheSessionsTheChipWouldList() {
        let records = ["a", "b", "c", "d"].map(record)
        let matches: [SessionChip: Set<String>] = [.changedFiles: ["claude|a", "claude|c", "claude|d"], .endedOnError: ["claude|b"]]
        let open = SessionsView.chipCounts(records, agent: nil, project: nil, day: nil, listed: nil, matches: matches)
        #expect(open[.changedFiles] == 3 && open[.endedOnError] == 1 && open[.endedOnLimit] == 0)
        let listed = SessionsView.chipCounts(records, agent: nil, project: nil, day: nil, listed: ["claude|a", "claude|b"], matches: matches)
        #expect(listed[.changedFiles] == 1)
        #expect(listed[.endedOnError] == 1)
        // The same rows the table gives once the chip is chosen: chip and list intersected.
        let rows = SessionsView.rowSet(records, search: "", agent: nil, hideChildRuns: true, showEmpty: true, sortOrder: [],
                                       allowed: (matches[.changedFiles] ?? []).intersection(["claude|a", "claude|b"])).rows
        #expect(rows.count == listed[.changedFiles])
    }
}
