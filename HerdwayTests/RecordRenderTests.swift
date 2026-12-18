import AppKit
import SwiftUI
import Testing
@testable import Herdway

// RECORD_PLAN §5's renders and VoiceOver checks: the Sessions table with its Ended column and chips; the inspector's
// Ended, Prompts (in its four states), Commands and Lost time blocks; the Overview's week line, and its absence in a
// quiet week; the quota card's limit line; the project card's retry line; the Switches row; the Doctor's bypass card —
// light and dark, written to `HERDWAY_UI_REVIEW_DIR` when it is set (`TEST_RUNNER_HERDWAY_UI_REVIEW_DIR` under
// xcodebuild). The words themselves are pinned in RecordEndingTests and RecordReaderTests; these hold the layout to
// its width and say what VoiceOver reads.

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct RecordRenderTests {
    private static let schemes: [ColorScheme] = [.light, .dark]

    /// A Claude Code 2.1.294 session that was stopped once, lost the connection once and then ran into the weekly limit;
    /// that answered prompts, asked to run two recursive deletes and a force push, and compacted twice.
    static func claudeSession(now: Date, id: String = "rec-claude") -> SessionRecord {
        var s = ActivityFixtures.record(id, agent: .claude, at: now.addingTimeInterval(-3 * 3600), minutes: 48, project: "/code/atlas-web")
        s.cliVersion = "2.1.294"
        s.endings = [
            TurnEnding(kind: .stoppedByYou, sentence: .interrupted, at: now.addingTimeInterval(-2.9 * 3600), record: 40),
            TurnEnding(kind: .lostConnection, code: "server_error", sentence: .connectionLost, at: now.addingTimeInterval(-2.7 * 3600), record: 88),
            TurnEnding(kind: .limit, code: "rate_limit", sentence: .weeklyLimit, window: .weekly, resetText: "3am (America/New_York)",
                       resetsAt: now.addingTimeInterval(9 * 3600), at: now.addingTimeInterval(-2.3 * 3600), record: 131, autoContinue: .armed),
        ]
        var t = PermissionTally()
        for _ in 0..<12 { t.add(PermissionSource(decision: "accept", source: "user_temporary")) }
        t.add(PermissionSource(decision: "accept", source: "user_permanent"))
        t.add(PermissionSource(decision: "reject", source: "user_reject"))
        for _ in 0..<31 { t.add(PermissionSource(decision: "accept", source: "config", reasonType: "rule")) }
        for _ in 0..<4 { t.add(PermissionSource(decision: "accept", source: "config", reasonType: "classifier")) }
        t.approvedPrefixes = ["npm test": 9, "git commit": 2, "make": 1]
        s.prompts = t
        s.permissionModes = ["default"]
        let once = PermissionSource(decision: "accept", source: "user_temporary")
        s.commandNotes = [CommandNote(kind: .recursiveDelete, places: [.insideProject], allowedBy: once, record: 52),
                          CommandNote(kind: .recursiveDelete, places: [.temporary], allowedBy: once, record: 77),
                          CommandNote(kind: .gitPushForce, places: [], allowedBy: PermissionSource(decision: "accept", source: "config", reasonType: "rule"), record: 120)]
        s.commandCounts = ["recursiveDelete": 2, "gitPushForce": 1]
        s.apiMs = 2_460_000
        s.apiWithoutRetriesMs = 2_100_000
        s.compactions = [Compaction(trigger: "auto", durationMs: 95_000, preTokens: 180_000, postTokens: 16_000, record: 60),
                         Compaction(trigger: "auto", durationMs: 101_000, preTokens: 176_000, postTokens: 15_000, record: 110)]
        s.linesAdded = 980
        s.linesRemoved = 260
        s.webSearches = 12
        return s
    }

    /// What the inspector reads back from the transcript for that session, by line.
    static let words = RecordWords(sentences: [88: "API Error: Connection lost mid-response. The response above may be incomplete.",
                                               131: "You've hit your weekly limit · resets 3am (America/New_York)"],
                                   commands: [52: ["rm -rf build && npm test"], 77: ["rm -rf /tmp/atlas-cache"],
                                              120: ["git push --force origin feature/csv-export"]])

    private func inspector(_ s: SessionRecord, words: RecordWords? = Self.words) -> some View {
        Form {
            EndedSection(session: s, words: words) { _ in }
            PromptsSection(session: s)
            CommandsSection(session: s, words: words) { _ in }
            LostTimeSection(session: s)
            RecordsNotReadSection(session: s)
        }
        .formStyle(.grouped)
    }

    // MARK: The inspector

    @Test func theInspectorBlocksRender() throws {
        let now = Date()
        for scheme in Self.schemes {
            try renderForReview(inspector(Self.claudeSession(now: now)).preferredColorScheme(scheme).background(HerdwayTheme.canvas),
                                size: NSSize(width: 420, height: 980), name: "record-inspector-claude-\(scheme)")
        }
    }

    /// T90's four states: recorded, not recorded by an older build, bypassed, and Codex.
    @Test func thePromptsBlockRendersInItsFourStates() throws {
        let now = Date()
        let recorded = Self.claudeSession(now: now)
        var older = recorded
        older.prompts = nil
        older.cliVersion = "2.1.280"
        var bypassed = older
        bypassed.permissionModes = ["bypassPermissions"]
        var codex = ActivityFixtures.record("rec-codex", agent: .codex, at: now.addingTimeInterval(-3600), project: "/code/atlas-web")
        codex.endings = []
        let states = [("recorded", recorded), ("not-recorded", older), ("bypassed", bypassed), ("codex", codex)]
        for (name, session) in states {
            #expect(!RecordCopy.promptLines(session).isEmpty, "\(name) says something")
            for scheme in Self.schemes {
                try renderForReview(Form { PromptsSection(session: session) }.formStyle(.grouped).preferredColorScheme(scheme).background(HerdwayTheme.canvas),
                                    size: NSSize(width: 420, height: 260), name: "record-prompts-\(name)-\(scheme)")
            }
        }
    }

    /// T95 in place: the whole inspector, so the agent's own counts sit where they are drawn — "Changed +980 / −260 lines
    /// (Claude Code's count)", the web searches, and a Codex thread's total "including 2 compactions, …" — beside the
    /// blocks above and Claude Code's recap block (empty here: the fixture has no transcript to read).
    @Test func theWholeInspectorRenders() throws {
        let now = Date()
        let claude = Self.claudeSession(now: now)
        var codex = ActivityFixtures.record("rec-codex-thread", agent: .codex, at: now.addingTimeInterval(-5 * 3600), minutes: 35,
                                            tokens: 2_400_000, project: "/code/orbit-cli")
        codex.endings = [TurnEnding(kind: .overloaded, code: "server_overloaded", sentence: .atCapacity, at: now.addingTimeInterval(-4.5 * 3600), record: 40)]
        codex.compactions = [Compaction(record: 12), Compaction(record: 30)]
        codex.compactionUsage = TokenUsage(input: 13_400, output: 2_350, cacheRead: 48_000)
        codex.commandCounts = [:]
        codex.commandNotes = []
        let model = AppModel()
        for (name, session) in [("claude", claude), ("codex", codex)] {
            for scheme in Self.schemes {
                try renderForReview(SessionInspector(session: session).environmentObject(model).preferredColorScheme(scheme).background(HerdwayTheme.canvas),
                                    size: NSSize(width: 420, height: 2000), name: "record-inspector-whole-\(name)-\(scheme)")
            }
        }
        #expect(RecordCopy.compactionPart(codex) == "including 2 compactions, 63.8K tokens")
        #expect(RecordCopy.linesChanged(claude) == "+980 / −260 lines (Claude Code's count)")
        #expect(RecordCopy.webSearches(claude) == "12 (Claude Code's count)", "the row is labelled Web searches")
    }

    /// SwiftUI has no accessibility nodes to give until it has drawn once.
    private func settle(_ until: @escaping () -> Bool) async throws {
        for _ in 0..<150 where !until() { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// VoiceOver reads each ending as one element, the agent's sentence in it once, and every control by name.
    @Test func theInspectorReadsTheAgentsSentenceOnce() async throws {
        let (window, host) = RightClick.host(inspector(Self.claudeSession(now: Date())), size: NSSize(width: 420, height: 980))
        defer { window.close() }
        try await settle { host.layoutSubtreeIfNeeded(); return AXTree.words(in: host).contains { $0.contains("Connection lost mid-response") } }
        let words = AXTree.words(in: host)
        #expect(words.filter { $0.contains("Connection lost mid-response") }.count == 1, "the sentence, once: \(words.prefix(40))")
        #expect(words.filter { $0.contains("hit your weekly limit") && $0.contains("Claude Code's words") }.count == 1, "\(words.prefix(40))")
        let controls = AXTree.controls(in: host)
        #expect(controls.allSatisfy { !$0.words.isEmpty }, "a control VoiceOver can only call \"button\": \(controls.filter { $0.words.isEmpty }.map(\.role))")
        #expect(controls.contains { $0.words.contains("Show Recursive delete in conversation") || $0.words.contains { $0.hasPrefix("Show ") && $0.hasSuffix(" in conversation") } })
    }

    /// The pane under the table speaks each record whole — who wrote it, what it said or ran, where, when — since its
    /// texts are selectable, and a merged element left them out.
    @Test func thePaneSaysWhoWroteEachRecordAndWhat() throws {
        let s = Self.claudeSession(now: Date())
        let endings = RecordFocus(sessionID: s.id, kind: .endings, title: "How turns ended", records: [88])
        #expect(SessionRecordsPane.spoken(session: s, focus: endings, line: 88, words: Self.words)
                    == "Claude Code, API Error: Connection lost mid-response. The response above may be incomplete., This record carries no time.")
        let commands = RecordFocus(sessionID: s.id, kind: .commands(.recursiveDelete), title: "Recursive delete", records: [52])
        let spoken = SessionRecordsPane.spoken(session: s, focus: commands, line: 52, words: Self.words)
        #expect(spoken.hasPrefix("Bash, rm -rf build && npm test, build — "), "\(spoken)")
        let ending = try #require(s.endings?.last)
        let said = RecordCopy.endingSpoken(ending, agent: .claude, words: Self.words.sentences[131], now: Date())
        #expect(said.hasPrefix("Claude Code hit your weekly limit, ") && said.hasSuffix("Claude Code's words: “You've hit your weekly limit · resets 3am (America/New_York)”"))
    }

    // MARK: Sessions

    private func sessionsModel(now: Date) -> AppModel {
        let model = AppModel()
        var records = ActivityFixtures.workingRecords(now: now)
        let claude = records.indices.filter { records[$0].agent == .claude && !records[$0].isChild }
        if claude.count >= 3 {
            records[claude[0]].memoryCalls = [MemoryCall(id: "memory-fixture", tool: "recall", at: now, outcome: "none")]
            records[claude[0]].endings = [TurnEnding(kind: .limit, code: "rate_limit", sentence: .weeklyLimit, window: .weekly,
                                                     resetsAt: now.addingTimeInterval(9 * 3600), at: records[claude[0]].endedAt, record: 12)]
            records[claude[1]].endings = [TurnEnding(kind: .lostConnection, code: "server_error", sentence: .connectionLost, at: records[claude[1]].endedAt, record: 30)]
            records[claude[2]].endings = [TurnEnding(kind: .stoppedByYou, sentence: .interrupted, at: records[claude[2]].endedAt, record: 7)]
            records[claude[2]].commandCounts = ["recursiveDelete": 1]
            records[claude[2]].commandNotes = [CommandNote(kind: .recursiveDelete, places: [.insideProject], record: 5)]
            // One session changed files, one of them still modified in git (HANDOFF_PLAN T98, T99).
            let project = records[claude[0]].projectPath
            var edited = FileEditTally(); edited.edits = 3; edited.linesAdded = 41; edited.linesRemoved = 12; edited.place = .insideProject
            edited.lastAt = records[claude[0]].endedAt; edited.changedAt = edited.lastAt; edited.lastLine = 9
            var created = FileEditTally(); created.creates = 1; created.createdLines = 120; created.place = .insideProject; created.lastAt = records[claude[0]].endedAt; created.changedAt = created.lastAt
            records[claude[0]].fileEdits = ["\(project)/Sources/Index.swift": edited, "\(project)/docs/plan.md": created]
            var checkout = GitCheckout(root: project, checkedAt: now, logSince: now.addingTimeInterval(-86_400))
            checkout.status = ["Sources/Index.swift": " M"]
            checkout.asked = ["docs/plan.md"]; checkout.tracked = ["docs/plan.md"]; checkout.logRead = true
            checkout.lastCommit = ["docs/plan.md": now]
            model.git = GitSnapshot(locations: ["\(project)/Sources/Index.swift": Located(location: .checkout(root: project, relative: "Sources/Index.swift", exists: true, folderExists: true), at: now),
                                                "\(project)/docs/plan.md": Located(location: .checkout(root: project, relative: "docs/plan.md", exists: true, folderExists: true), at: now)],
                                    checkouts: [project: checkout], checkedAt: now)
        }
        if let candidate = claude.first {
            // This fixture is also run before 9am, when workingRecords' calendar-day rows are in the future.
            let ended = now.addingTimeInterval(-1800)
            records[candidate].startedAt = now.addingTimeInterval(-3600)
            records[candidate].endedAt = ended
            records[candidate].endings?[0].at = ended
            records[candidate].lastPromptAt = records[candidate].startedAt
        }
        // The additional Pick-ups chip also has exactly one real match: only this
        // pair has known ordinary hosts, and the Codex source started first.
        if let receiver = claude.first, let source = records.firstIndex(where: { $0.agent == .codex && !$0.isChild }), let at = records[receiver].startedAt {
            records[receiver].hostSurface = .claudeTerminal
            records[receiver].memoryCalls = [MemoryCall(id: "recall", tool: "recall", at: now, outcome: "none"), MemoryCall(id: "pickup", tool: "pickup", at: now, outcome: "found")]
            records[source].hostSurface = .codexTerminal
            records[source].projectPath = records[receiver].projectPath
            records[source].startedAt = at.addingTimeInterval(-3600)
            records[source].endedAt = at.addingTimeInterval(-1800)
        }
        for i in records.indices where records[i].endings == nil && records[i].recordsAreRead { records[i].endings = [] }
        for i in records.indices where records[i].fileEdits == nil && records[i].editsAreRead { records[i].fileEdits = [:] }
        model.sessions.sessions = records
        model.sessions.indexedAt = now
        var coverage = SessionCoverage(); coverage.filesIndexed = 60; coverage.filesSeen = 60
        model.sessions.coverage = [.claude: coverage, .codex: coverage]
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.lastRefresh = now
        model.rebuildCoverage()
        return model
    }

    @Test func theSessionsTableRendersItsEndedColumnAndChips() throws {
        let now = Date()
        for (name, size) in FirstViewportTests.sizes {
            for scheme in Self.schemes {
                try renderForReview(SessionsView().environmentObject(sessionsModel(now: now)).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                    size: size, name: "record-sessions-\(name)-\(scheme)")
            }
        }
    }

    /// Beside an open inspector in a 1100-pt window the table and its controls have 447–527 pt: the chips shorten rather
    /// than crowd the project picker to an icon and clip their last one (the independent review, 2026-10-09).
    @Test func theChipsFitBesideAnOpenInspector() throws {
        let now = Date()
        for width in [527.0, 447.0] {
            try renderForReview(SessionsView().environmentObject(sessionsModel(now: now)).background(HerdwayTheme.canvas),
                                size: NSSize(width: width, height: 708), name: "record-sessions-beside-inspector-\(Int(width))")
        }
    }

    /// Each chip says how many sessions it lists.
    @Test func theChipsReadTheirCounts() async throws {
        let model = sessionsModel(now: Date())
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 1300, height: 760))
        defer { window.close() }
        try await settle { host.layoutSubtreeIfNeeded(); return AXTree.words(in: host).contains("Ended on a limit, 1 session") }
        let words = AXTree.words(in: host)
        #expect(words.contains("Ended on a limit, 1 session"), "\(words.filter { $0.contains("Ended") || $0.contains("Commands") })")
        #expect(words.contains("Ended on an error, 1 session"))
        #expect(words.contains("Commands worth a look, 1 session"))
        #expect(words.contains("Changed files, 1 session"), "\(words.filter { $0.contains("hanged") || $0.contains("ncommitted") })")
        #expect(words.contains("Edits uncommitted, 1 session"), "git's answer, as of its last check")
    }

    private func sessionsTable(in host: NSView) -> NSTableView? {
        TableFit.tables(host).first { $0.tableColumns.count > 5 }
    }

    /// Press the real controls: changing a chip also resizes the native table from the whole history to one row.
    /// A pure filter test misses the layout work that froze the window after repeated limit-chip clicks.
    @Test(arguments: [1300.0, 1100.0, 527.0, 447.0])
    func repeatedChipPressesKeepTheSessionsTableResponsive(_ width: Double) async throws {
        let model = sessionsModel(now: Date())
        let allRows = model.sessions.sessions.count
        #expect(model.notFollowedUp.count == 1)
        let (window, host) = RightClick.host(SessionsView().environmentObject(model),
                                             size: NSSize(width: width, height: 760))
        defer { window.close() }
        try await settle { host.layoutSubtreeIfNeeded(); return self.sessionsTable(in: host)?.numberOfRows == allRows }
        try #require(sessionsTable(in: host)?.numberOfRows == allRows)
        for chip in SessionChip.allCases {
            let label = "\(chip.title), 1 session"
            for click in 0..<8 {
                try #require(AXTree.press(label, in: host), "\(chip.title), click \(click + 1), width \(width)")
                let expected = click.isMultiple(of: 2) ? 1 : allRows
                try await settle { host.layoutSubtreeIfNeeded(); return self.sessionsTable(in: host)?.numberOfRows == expected }
                try #require(sessionsTable(in: host)?.numberOfRows == expected,
                             "\(chip.title), click \(click + 1), width \(width): the table must finish updating")
            }
        }
    }

    /// Restoring a large history in a visible window exercises AppKit's mounted row-view reuse. Hidden-window
    /// fixtures missed the reported freeze on the second click, which expanded five matches back to 1,217 rows.
    @Test func repeatedLimitChipPressesKeepALargeVisibleHistoryResponsive() async throws {
        let now = Date()
        let model = sessionsModel(now: now)
        let allRows = 1_500
        let limitedRows = 5
        model.sessions.sessions = (0..<allRows).map { i in
            var session = ActivityFixtures.record("limit-click-\(i)", agent: i.isMultiple(of: 2) ? .claude : .codex,
                                                  at: now.addingTimeInterval(-Double(i + 1) * 3_600))
            session.endings = i.isMultiple(of: allRows / limitedRows)
                ? [TurnEnding(kind: .limit, code: "rate_limit", sentence: .weeklyLimit, window: .weekly,
                              at: session.endedAt, record: 12)]
                : []
            return session
        }
        model.rebuildCoverage()
        try #require(model.recordedFacts.chipMatches[.endedOnLimit]?.count == limitedRows)
        let size = NSSize(width: 1300, height: 760)
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: size)
        defer { window.close() }
        window.orderFront(nil)
        try #require(window.isVisible, "the regression needs mounted, visible native table rows")
        try await settle { host.layoutSubtreeIfNeeded(); return self.sessionsTable(in: host)?.numberOfRows == allRows }
        try #require(sessionsTable(in: host)?.numberOfRows == allRows)
        try await Task.sleep(for: .milliseconds(100))
        for click in 0..<6 {
            let table = try #require(sessionsTable(in: host))
            #expect(table.visibleRect.height <= size.height + 1,
                    "the table viewport must stay within the window rather than instantiate the whole history")
            let viewport = try #require(table.enclosingScrollView?.contentView)
            #expect(viewport.bounds.height <= size.height + 1)
            try #require(AXTree.press("Ended on a limit, 5 sessions", in: host), "click \(click + 1)")
            let expected = click.isMultiple(of: 2) ? limitedRows : allRows
            try await settle { host.layoutSubtreeIfNeeded(); return self.sessionsTable(in: host)?.numberOfRows == expected }
            try #require(sessionsTable(in: host)?.numberOfRows == expected, "click \(click + 1): the large table must finish updating")
            // Let AppKit finish the scheduled row update; row counts can land before its hosted-cell
            // teardown, which is where the live window stalled.
            try await Task.sleep(for: .milliseconds(100))
            let updated = try #require(sessionsTable(in: host))
            var mountedRows = 0
            updated.enumerateAvailableRowViews { _, _ in mountedRows += 1 }
            #expect(mountedRows < 100, "click \(click + 1): only viewport rows should be mounted, got \(mountedRows)")
        }
        let restored = try #require(sessionsTable(in: host))
        #expect(restored.visibleRect.height <= size.height + 1)
        let restoredViewport = try #require(restored.enclosingScrollView?.contentView)
        #expect(restoredViewport.bounds.height <= size.height + 1)
    }

    /// Filtering out the selected row closes its conversation as the table shrinks; repeated toggles must still
    /// restore the full list and leave that conversation closed.
    @Test func repeatedLimitChipPressesClearAFilteredOutSelection() async throws {
        let model = sessionsModel(now: Date())
        let unwanted = try #require(model.sessions.sessions.first { !SessionChip.endedOnLimit.matches($0) })
        model.sessionSelection = unwanted.id
        let allRows = model.sessions.sessions.count
        let (window, host) = RightClick.host(SessionsView().environmentObject(model),
                                             size: NSSize(width: 1300, height: 760))
        defer { window.close() }
        try await settle {
            host.layoutSubtreeIfNeeded()
            return self.sessionsTable(in: host)?.numberOfRows == allRows && AXTree.contains("Close session details", in: host)
        }
        try #require(AXTree.contains("Close session details", in: host), "the chosen session's conversation opened")
        for click in 0..<8 {
            try #require(AXTree.press("Ended on a limit, 1 session", in: host))
            let expected = click.isMultiple(of: 2) ? 1 : allRows
            try await settle {
                host.layoutSubtreeIfNeeded()
                return self.sessionsTable(in: host)?.numberOfRows == expected && !AXTree.contains("Close session details", in: host)
            }
            try #require(sessionsTable(in: host)?.numberOfRows == expected, "click \(click + 1): the table must finish updating")
            #expect(!AXTree.contains("Close session details", in: host), "the filtered-out conversation stays closed")
        }
    }

    /// Changing the chip recreates the native table to avoid its large row-diff hang. Its selection belongs to
    /// Sessions, so a conversation that still matches stays open and its replacement row stays selected.
    @Test func repeatedLimitChipPressesKeepAMatchingSelection() async throws {
        let model = sessionsModel(now: Date())
        let matching = try #require(model.sessions.sessions.first { SessionChip.endedOnLimit.matches($0) })
        model.sessionSelection = matching.id
        let allRows = model.sessions.sessions.count
        let (window, host) = RightClick.host(SessionsView().environmentObject(model),
                                             size: NSSize(width: 1300, height: 760))
        defer { window.close() }
        try await settle {
            host.layoutSubtreeIfNeeded()
            guard let table = self.sessionsTable(in: host) else { return false }
            return table.numberOfRows == allRows && table.selectedRow >= 0 && AXTree.contains("Close session details", in: host)
        }
        try #require(AXTree.contains("Close session details", in: host), "the matching session's conversation opened")
        for click in 0..<8 {
            try #require(AXTree.press("Ended on a limit, 1 session", in: host))
            let expected = click.isMultiple(of: 2) ? 1 : allRows
            try await settle {
                host.layoutSubtreeIfNeeded()
                guard let table = self.sessionsTable(in: host) else { return false }
                return table.numberOfRows == expected && table.selectedRow >= 0 && AXTree.contains("Close session details", in: host)
            }
            let table = try #require(sessionsTable(in: host))
            try #require(table.numberOfRows == expected, "click \(click + 1): the table must finish updating")
            #expect(table.selectedRow >= 0, "click \(click + 1): the matching row stays selected in the replacement table")
            #expect(AXTree.contains("Close session details", in: host), "the matching conversation stays open")
        }
    }

    /// The column cell reads its kind; a finished session's cell says no early end was recorded — not that every turn
    /// finished — and one whose record was not read says so. (The table's own rows are not reachable offscreen, so the
    /// cell is hosted on its own.)
    @Test func theEndedCellReadsItsKind() async throws {
        let now = Date()
        var limit = ActivityFixtures.record("cell-limit", agent: .claude, at: now, project: "/code/atlas-web")
        limit.endings = [TurnEnding(kind: .limit, window: .weekly, record: 3), TurnEnding(kind: .stoppedByYou, record: 9)]
        var finished = limit
        finished.endings = []
        var unread = ActivityFixtures.record("cell-codex", agent: .codex, at: now, project: "/code/atlas-web")
        unread.endings = nil
        let (window, host) = RightClick.host(VStack { EndedCell(session: limit); EndedCell(session: finished); EndedCell(session: unread) },
                                             size: NSSize(width: 200, height: 120))
        defer { window.close() }
        try await settle { host.layoutSubtreeIfNeeded(); return AXTree.words(in: host).contains { $0.hasPrefix("Ended: ") } }
        let words = AXTree.words(in: host)
        #expect(words.contains("Ended: stopped by you, and 1 more"), "\(words)")
        #expect(EndedCell.spoken("limit") == "Ended: limit" && EndedCell.spoken("lost connection +12") == "Ended: lost connection, and 12 more")
        #expect(words.contains("No early end recorded"), "\(words)")
        #expect(words.contains("Not read"), "\(words)")
    }

    // MARK: The Overview

    private func overviewWithWeek(_ model: AppModel, now: Date) {
        var week = InterruptionWeek(since: now.addingTimeInterval(-6 * 86_400))
        week.counts = [.limit: 3, .lostConnection: 9, .stoppedByYou: 4]
        week.limitRecords = 30
        week.compactions = 12
        week.compactionSeconds = 19 * 60
        week.hasReadRecords = true
        let stops = OverviewVerdict.build(latency: [], startupMedian: nil, startupSplit: nil, contextWindow: 0, totals: ComparableTotals(),
                                          commonDays: 0, quota: QuotaSnapshot(), spender: nil, now: now, week: week).sentences.filter { $0.topic == .stops }
        model.verdict.sentences += stops
    }

    @Test func theOverviewSaysTheWeekAndNothingInAQuietOne() throws {
        let quiet = designModel()
        #expect(!quiet.verdict.sentences.contains { $0.topic == .stops }, "a quiet week has no line")
        let busy = designModel()
        overviewWithWeek(busy, now: busy.quotaDisplayDate)
        let line = try #require(busy.verdict.sentences.first { $0.topic == .stops }?.headline)
        let beforeCompactions = line.components(separatedBy: ", ").first ?? line
        #expect(beforeCompactions.split(whereSeparator: \.isWhitespace).count <= 16, "\(line)")
        for (name, size) in FirstViewportTests.sizes {
            for scheme in Self.schemes {
                try renderForReview(OverviewView().environmentObject(busy).groupBoxStyle(HerdwayCardStyle()).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                    size: size, name: "record-overview-week-\(name)-\(scheme)")
                try renderForReview(OverviewView().environmentObject(quiet).groupBoxStyle(HerdwayCardStyle()).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                    size: size, name: "record-overview-quiet-\(name)-\(scheme)")
            }
        }
    }

    /// The quota card says when the current window's limit was reached, from the records that ran into it.
    @Test func theQuotaCardSaysWhenTheLimitWasReached() throws {
        let model = designModel()
        let now = model.quotaDisplayDate
        let window = try #require(model.quota.windows.first { $0.agent == .claude && $0.label == "7-day" })
        let reset = try #require(window.resetsAt)
        var records: [SessionRecord] = []
        for i in 0..<3 {
            var r = ActivityFixtures.record("limit-\(i)", agent: .claude, at: now.addingTimeInterval(-5 * 3600 - Double(i) * 60), project: "/code/atlas-web")
            r.endings = [TurnEnding(kind: .limit, code: "rate_limit", sentence: .weeklyLimit, window: .weekly, resetsAt: reset.addingTimeInterval(Double(i) * 20),
                                    at: now.addingTimeInterval(-4.5 * 3600 + Double(i) * 30), record: 9)]
            records.append(r)
        }
        model.recordedFacts = RecordedFacts.build(records, now: now)
        let line = try #require(RecordCopy.limitReachedLine(model.recordedFacts.events(in: window, now: now), now: now))
        #expect(line.contains("3 sessions"), "\(line)")
        // The Overview keeps its grid of windows collapsed until it is opened, so the card is drawn on its own.
        for scheme in Self.schemes {
            try renderForReview(QuotaWindowCard(window: window, now: now).environmentObject(model).padding(16)
                                    .groupBoxStyle(HerdwayCardStyle()).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                size: NSSize(width: 420, height: 560), name: "record-quota-limit-\(scheme)")
        }
    }

    // MARK: Projects, Switches, Doctor

    @Test func theLatencyCardCarriesTheRetryLine() throws {
        let b = LatencyBreakdown(projectPath: "/code/atlas-web", sessionId: "s", when: Date().addingTimeInterval(-3600), apiMs: 41 * 60_000,
                                 apiWithoutRetriesMs: 35 * 60_000, toolMs: 9 * 60_000, wallMs: 62 * 60_000, hookMs: 1_200, hookCount: 40,
                                 mcpColdStartMs: 0, mcpServersMeasured: 0, mcpServersUnmeasured: 0)
        var f = ProjectRecordFacts()
        f.retrySessions = 12; f.retryMedianMs = 20_000; f.retryShareMedian = 0.03
        let retries = try #require(RecordCopy.projectRetries(f))
        for scheme in Self.schemes {
            try renderForReview(LatencyCard(breakdown: b, retries: retries).padding(16).preferredColorScheme(scheme).background(HerdwayTheme.canvas),
                                size: NSSize(width: 820, height: 300), name: "record-latency-retries-\(scheme)")
        }
        let (window, host) = RightClick.host(LatencyCard(breakdown: b, retries: retries), size: NSSize(width: 820, height: 300))
        defer { window.close() }
        #expect(AXTree.words(in: host).contains(retries))
    }

    private func bypassRecords(now: Date) -> [SessionRecord] {
        (0..<5).map { i in
            var r = ActivityFixtures.record("bypass-\(i)", agent: .claude, at: now.addingTimeInterval(-Double(i + 1) * 86_400), project: "/code/atlas-web")
            r.permissionModes = i < 3 ? ["bypassPermissions"] : ["default"]
            r.commandCounts = i == 0 ? ["recursiveDelete": 4, "processKill": 1] : [:]
            r.commandNotes = []
            r.endings = []
            return r
        }
    }

    @Test func theSwitchesRowRenders() throws {
        let now = Date()
        let home = TestSandbox.tempDirectory("record-switches")
        let claude = ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path, userSettings: [:], state: [:], localSettings: [:])
        let row = SwitchInventory.permissionModeRow(claude: claude, records: bypassRecords(now: now), now: now)
        #expect(row.agreement == .disagrees && row.configured == nil, "most sessions bypassed what no file sets")
        let model = AppModel()
        model.switches = [row]
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        for scheme in Self.schemes {
            try renderForReview(SwitchesView().environmentObject(model).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                size: NSSize(width: 867, height: 420), name: "record-switches-\(scheme)")
        }
    }

    @Test func theDoctorsBypassCardRenders() throws {
        let now = Date()
        let home = TestSandbox.tempDirectory("record-bypass")
        let claude = ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path,
                                  userSettings: ["permissions": ["defaultMode": "bypassPermissions"]], state: [:], localSettings: [:])
        let finding = try #require(DoctorEngine.claudePermissionPosture(claude, bypassed: BypassedSessions.build(bypassRecords(now: now), now: now)))
        #expect(finding.fixes.map(\.label) == ["Open those sessions"])
        let model = AppModel()
        for scheme in Self.schemes {
            try renderForReview(FindingRow(finding: finding, expanded: true, onToggle: {}).environmentObject(model).padding(16)
                                    .preferredColorScheme(scheme).background(HerdwayTheme.canvas),
                                size: NSSize(width: 760, height: 320), name: "record-doctor-bypass-\(scheme)")
        }
    }
}
