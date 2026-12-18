import AppKit
import SwiftUI
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct SessionProjectScopeTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    @Test func inconsistentSessionTimestampsDoNotProduceNegativeDurations() {
        var session = ActivityFixtures.record("clock-order", at: now)
        for elapsed in [-0.18, -10.0] {
            session.endedAt = now.addingTimeInterval(elapsed)
            #expect(session.durationSeconds == nil)
        }
        session.endedAt = now
        #expect(session.durationSeconds == 0)
        session.endedAt = now.addingTimeInterval(60)
        #expect(session.durationSeconds == 60)
        session.endedAt = nil
        #expect(session.durationSeconds == nil)
    }

    private func record(_ id: String, project: String, parent: String? = nil,
                        agent: AgentKind = .claude, empty: Bool = false) -> SessionRecord {
        ActivityFixtures.record(id, agent: agent, at: now, project: project, parent: parent, empty: empty)
    }

    @Test func exactProjectIdentityKeepsNamesakesAndNestedRepositoriesSeparate() {
        let records = [record("one", project: "/code/app"), record("two", project: "/work/app"),
                       record("nested", project: "/code/app/package"), record("unknown", project: "")]
        let rows = SessionsView.rows(records, search: "", agent: nil, hideChildRuns: true,
                                     sortOrder: [], project: "/code/app")
        #expect(rows.map(\.sessionId) == ["one"])
        #expect(SessionProjectOption.contains(records[3], project: nil))
        #expect(!SessionProjectOption.contains(records[3], project: "/code/app"))
        #expect(SessionProjectOption.build(records).count == 3)
    }

    @Test func aliasesShareOneProjectAndOneSearchScope() {
        let records = [record("one", project: "/private/tmp/recovery/app/"), record("two", project: "/tmp/recovery/app"),
                       record("other", project: "/tmp/recovery/app-next")]
        let options = SessionProjectOption.build(records)
        #expect(options.first { $0.path == "/tmp/recovery/app" }?.records == 2)
        let scope = SessionsView.searchScope(records, agent: nil, hideChildRuns: true, showEmpty: false,
                                             project: "/private/tmp/recovery/app/")
        #expect(Set(scope.sessions.map(\.sessionId)) == ["one", "two"])
    }

    @Test func projectPickerSearchesPathsAndDisambiguatesEqualNames() {
        let options = SessionProjectOption.build([record("a", project: "/work/app"), record("b", project: "/code/app"),
                                                  record("c", project: "/code/Café")])
        #expect(SessionProjectOption.matching(options, query: "  code app ").map(\.path) == ["/code/app"])
        #expect(SessionProjectOption.matching(options, query: "cafe").map(\.path) == ["/code/Café"])
        #expect(SessionProjectOption.matching(options, query: "app").map(\.path) == ["/code/app", "/work/app"])
    }

    @Test func projectScopeIntersectsAgentDayAndHiddenRuns() {
        var yesterday = record("yesterday", project: "/code/app")
        yesterday.startedAt = now.addingTimeInterval(-86_400)
        yesterday.endedAt = now.addingTimeInterval(-86_000)
        let records = [record("parent", project: "/code/app"), record("child", project: "/code/app", parent: "parent"),
                       record("other-child", project: "/work/app", parent: "other"),
                       record("codex", project: "/code/app", agent: .codex), yesterday,
                       record("empty", project: "/code/app", empty: true)]
        let day = DateInterval(start: now.addingTimeInterval(-1), duration: 3_600)
        let scope = SessionsView.searchScope(records, agent: .claude, hideChildRuns: true, showEmpty: false,
                                             day: day, project: "/code/app")
        #expect(scope.sessions.map(\.sessionId) == ["parent"])
        #expect(scope.hiddenRuns == 1)
        let rows = SessionsView.rowSet(records, search: "", agent: .claude, hideChildRuns: true,
                                       showEmpty: false, sortOrder: [], day: day, project: "/code/app")
        #expect(rows.folded == 1)
    }

    /// A re-read ("Tool calls too", or a rescan that grew the transcript) empties the found rows until it lands; the
    /// conversation being read stays open through it and closes only once its own re-read finds nothing.
    @Test func aReReadDoesNotCloseTheOpenConversation() {
        let open = record("open", project: "/code/app"), other = record("other", project: "/code/app")
        let scope = [open, other]
        let found = TranscriptSearch.Finding(id: open.id, bytes: open.searchBytes,
                                             outcome: .searched(.init(total: 2)))
        let stale = TranscriptSearch.Finding(id: open.id, bytes: open.searchBytes - 1,
                                             outcome: .searched(.init(total: 2)))
        let settledEmpty = TranscriptSearch.Finding(id: open.id, bytes: open.searchBytes,
                                                    outcome: .searched(.init(total: 0)))
        #expect(SessionsView.keepsSelection(open.id, rows: [open], searchScope: scope, findings: [open.id: found]))
        #expect(SessionsView.keepsSelection(open.id, rows: [], searchScope: scope, findings: [:]), "re-read pending")
        #expect(SessionsView.keepsSelection(open.id, rows: [], searchScope: scope, findings: [open.id: stale]),
                "the transcript grew; its re-read has not landed")
        #expect(!SessionsView.keepsSelection(open.id, rows: [], searchScope: scope, findings: [open.id: settledEmpty]))
        #expect(!SessionsView.keepsSelection(open.id, rows: [other], searchScope: [other], findings: [:]),
                "a session no longer listed closes")
        #expect(!SessionsView.keepsSelection(open.id, rows: [other], searchScope: nil, findings: [:]),
                "without a search the rows are the list")
    }

    @Test func theProjectFilterAgreesWithTheFullNormalisation() {
        let paths = ["/code/app", "/code/app/", "/private/tmp/x", "/tmp/x", "/private/var/folders/a", "/private",
                     "/code//app", "/code/./app", "/code/sub/../app", "/code/app/.", "/code/app/..", "~/code/app",
                     "relative/app", "/", "/privateer/app", "/code/app.d", "/code/.app", "/code/..app"]
        for path in paths {
            #expect(SessionProjectOption.normalized(path) == ProjectAssembler.normalize(path), "\(path)")
        }
        let records = paths.map { record($0, project: $0) }
        for project in paths {
            for r in records {
                #expect(SessionProjectOption.contains(r, project: project)
                        == (ProjectAssociation.canonicalFolder(r.projectPath) == ProjectAssembler.normalize(project)),
                        "\(r.projectPath) in \(project)")
            }
        }
    }

    @Test func thePickerFindsTheAbbreviatedPathItShows() {
        let options = SessionProjectOption.build([record("a", project: FS.home.appending(path: "code/app").path),
                                                  record("b", project: "/work/app")])
        #expect(SessionProjectOption.matching(options, query: "~/code").map(\.path) == [FS.home.appending(path: "code/app").path])
    }

    @MainActor @Test func wideningAProjectSearchReadsOnlyNewTranscripts() async throws {
        let oneFile = SaidFixtures.write([SaidFixtures.claudePrompt("Recover the migration decision")])
        let twoFile = SaidFixtures.write([SaidFixtures.claudeReply("The migration decision is here")])
        var one = SaidFixtures.record("one", path: oneFile.path)
        var two = SaidFixtures.record("two", path: twoFile.path)
        one.projectPath = "/code/app"; two.projectPath = "/work/app"
        let search = TranscriptSearchController()
        let query = try #require(TranscriptSearch.Query("migration decision", includeTools: false))
        let scope = SessionsView.searchScope([one, two], agent: nil, hideChildRuns: true, showEmpty: false, project: "/code/app")
        search.start(query, scope: scope.sessions)
        await search.settled()
        #expect(Set(search.findings.keys) == [one.id])
        #expect(search.result(for: one)?.total == 1)
        search.rescope([one, two])
        await search.settled()
        #expect(Set(search.findings.keys) == [one.id, two.id])
        #expect(search.result(for: two)?.total == 1)
        search.rescope([two])
        await search.settled()
        let summary = TranscriptSearch.summary(scope: [two], findings: search.findings, hiddenRuns: 0)
        #expect(summary.searched == 1)
        #expect(summary.passages == 1)
    }
}

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct SessionRecoveryNavigationTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    @Test func conversationSearchFollowsNewGitMatchesWithoutARescan() async throws {
        let model = FinderFixtures.model(finder: RecordingFinder())
        let folder = TestSandbox.tempDirectory("git-search-scope")
        let records = ["first", "second"].map { id in
            let file = SaidFixtures.write([SaidFixtures.claudePrompt("needle in \(id)")], "\(id).jsonl", in: folder)
            return SaidFixtures.record(id, path: file.path, title: "needle \(id)", now: Date())
        }
        model.sessions.sessions = records
        model.sessions.indexedAt = Date()
        model.lastRefresh = Date()
        model.rebuildCoverage()
        model.editFacts.uncommitted = [records[0].id]
        model.editFacts.checkedAt = Date()
        let (window, host) = RightClick.host(SessionsView(search: "needle").environmentObject(model),
                                            size: NSSize(width: 1200, height: 850))
        defer { window.close() }
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(AXTree.press("Edits uncommitted, 1 session", in: host))
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(AXTree.press("Search conversations", in: host))
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if AXTree.words(in: host).contains("1 passage in 1 session") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(AXTree.words(in: host).contains("1 passage in 1 session"))

        // Git can finish or be rechecked independently of the session index.
        model.editFacts.uncommitted.insert(records[1].id)
        model.editFacts.checkedAt = Date()
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if AXTree.words(in: host).contains("2 passages in 2 sessions") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(AXTree.words(in: host).contains("2 passages in 2 sessions"))
    }

    @Test func recentConversationsFollowLatestActivityAndExcludeUnusedRuns() {
        let model = FinderFixtures.model(finder: RecordingFinder())
        var resumed = ActivityFixtures.record("resumed", at: now.addingTimeInterval(-86_400))
        resumed.endedAt = now
        let ordinary = ActivityFixtures.record("ordinary", at: now.addingTimeInterval(-3_600))
        let child = ActivityFixtures.record("child", at: now, parent: "resumed")
        let empty = ActivityFixtures.record("empty", at: now, empty: true)
        var undated = ActivityFixtures.record("undated", at: now)
        undated.startedAt = nil; undated.endedAt = nil
        model.sessions.sessions = [ordinary, child, empty, undated, resumed]
        let sections = PaletteCatalog.build(from: model).search("")
        #expect(sections.first?.heading == "Pick up where you left off")
        #expect(sections.first?.items.map(\.target) == [.session(id: resumed.id), .session(id: ordinary.id)])
        #expect(sections.map(\.kind) == [.session, .destination, .command])
        #expect(RecentSessions.select(from: model.sessions.sessions).map(\.id) == [resumed.id, ordinary.id])
    }

    @Test func historyExcludesOnlyTheLiveAgentSessionAndFillsTheVacancy() {
        let live = ActivityFixtures.record("shared", agent: .claude, at: now)
        let other = ActivityFixtures.record("shared", agent: .codex, at: now.addingTimeInterval(-3))
        let earlier = ActivityFixtures.record("earlier", at: now.addingTimeInterval(-8))
        let rows = RecentSessions.select(from: [earlier, live, other], limit: 2, excluding: [live.id])
        #expect(rows.map(\.id) == [other.id, earlier.id])
    }

    @Test func recentConversationsAreCappedAndStableAcrossIndexOrdering() {
        let model = FinderFixtures.model(finder: RecordingFinder())
        let records = (0..<6).map { ActivityFixtures.record("s\($0)", at: now) }
        model.sessions.sessions = records
        let forward = PaletteCatalog.build(from: model).search(" ").first?.items
        model.sessions.sessions = records.reversed()
        let backward = PaletteCatalog.build(from: model).search("").first?.items
        #expect(forward?.map(\.id) == backward?.map(\.id))
        #expect(forward?.count == 3)
        #expect(RecentSessions.select(from: records).map(\.id) == RecentSessions.select(from: records.reversed()).map(\.id))
        #expect(RecentSessions.select(from: records).map(\.id) == Array(records.prefix(3)).map(\.id))
        #expect(RecentSessions.select(from: records, limit: 0).isEmpty)
        #expect(RecentSessions.select(from: records, limit: -1).isEmpty)
    }

    @Test func overviewRecentActionsKeepNavigationAndCopySeparate() async throws {
        let finder = RecordingFinder()
        let model = FinderFixtures.model(finder: finder)
        let session = ActivityFixtures.record("recent", at: now, project: "/code/my project's app",
                                              resume: "claude --resume recent")
        model.openSessions(chip: .endedOnLimit, sessionIDs: ["claude|earlier"])
        model.sessionQuery.day = now
        model.sessionQuery.project = .folder("/work/earlier")
        let (window, host) = RightClick.host(RecentSessionsCard(sessions: [session]).environmentObject(model),
                                             size: NSSize(width: 760, height: 200))
        defer { window.close() }
        let title = RecentSessions.title(session)
        let copy = "Copy resume command for \(title)"
        for _ in 0..<60 where !AXTree.contains(copy, in: host) {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(AXTree.press(copy, in: host))
        #expect(finder.copied == [SessionResume.line(projectPath: session.projectPath, command: "claude --resume recent")])
        #expect(model.actionNotice == SessionResume.copiedNotice)
        #expect(model.sessionSelection == nil, "copying does not navigate or start a session")

        #expect(AXTree.press("Open \(title), \(session.agent.displayName), \(session.projectLabel)", in: host))
        #expect(model.sessionSelection == session.id)
        #expect(model.sessionQuery.day == nil && model.sessionQuery.project == .all && model.sessionQuery.chip == nil && model.sessionQuery.exact == nil)
        #expect(model.sectionRequest == .sessions)
        #expect(AXTree.press("All sessions", in: host))
        #expect(model.sessionSelection == nil)
        #expect(model.sessionQuery == SessionQuery(source: "Overview"))
    }

    @Test func overviewRecentRowsHandleUntitledAndNonresumableConversations() async throws {
        var session = ActivityFixtures.record("desktop", agent: .cursor, at: now)
        session.title = " \n"
        session.firstPrompt = "  Recover the\n  migration decision  "
        session.resumeCommand = nil
        #expect(RecentSessions.title(session) == "Recover the migration decision")
        let model = FinderFixtures.model(finder: RecordingFinder())
        let (window, host) = RightClick.host(RecentSessionRow(session: session).environmentObject(model),
                                             size: NSSize(width: 560, height: 90))
        defer { window.close() }
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(!AXTree.words(in: host).contains { $0.contains("Copy resume command") })
        #expect(AXTree.press("Open Recover the migration decision, \(session.agent.displayName), \(session.projectLabel)", in: host))
        #expect(model.sessionSelection == session.id)
        session.title = "(untitled)"
        session.firstPrompt = " \n"
        #expect(RecentSessions.title(session) == "Untitled conversation")
    }

    /// The featured/compact arrangement must keep every conversation reachable when it changes to a stack.
    /// Long titles and paths exercise the actual native controls, not just the layout's proposed width.
    @Test(arguments: [560.0, 840.0, 1120.0])
    func recentWorkKeepsEveryConversationReachable(_ width: Double) async throws {
        for scheme in [ColorScheme.light, .dark] {
            let model = FinderFixtures.model(finder: RecordingFinder())
            let sessions = (0..<3).map { index in
                var row = ActivityFixtures.record("studio-\(index)", at: now.addingTimeInterval(-Double(index * 60)),
                                                 project: "/code/a-project-with-a-long-descriptive-name")
                row.title = "Review the workspace and recover the migration decision from conversation \(index)"
                row.resumeCommand = nil
                return row
            }
            let root = RecentSessionsCard(sessions: sessions).environmentObject(model)
                .background(HerdwayTheme.canvas).preferredColorScheme(scheme)
            let (window, host) = RightClick.host(root, size: NSSize(width: width, height: 460))
            defer { window.close() }
            for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
            for session in sessions {
                let label = "Open \(RecentSessions.title(session)), \(session.agent.displayName), \(session.projectLabel)"
                let frame = try #require(AXFrames.frame(of: label, in: host))
                #expect(frame.minX >= -1 && frame.maxX <= width + 1 && frame.minY >= -1 && frame.maxY <= 461,
                        "\(label) at \(width): \(frame)")
                #expect(frame.width >= 28 && frame.height >= 28)
                try #require(AXTree.press(label, in: host))
                #expect(model.sessionSelection == session.id)
            }
            try #require(AXTree.press("All sessions", in: host))
            #expect(model.sessionSelection == nil)
            if let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
                let folder = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try #require(Snapshotter.capture(window)).write(to: folder.appending(path: "recent-work-\(Int(width))-\(scheme).png"))
            }
        }
    }

    @Test func projectAndDayRoutesReplaceEarlierRequests() {
        let model = FinderFixtures.model(finder: RecordingFinder())
        model.openSessions(chip: .endedOnLimit, sessionIDs: ["claude|old"])
        model.sessionSelection = "claude|old"
        model.sessionQuery.day = now
        model.openSessions(in: "/private/tmp/app/")
        #expect(model.sessionQuery.project == .folder("/tmp/app"))
        #expect(model.sessionSelection == nil && model.sessionQuery.day == nil)
        #expect(model.sessionQuery.chip == nil && model.sessionQuery.exact == nil)
        #expect(model.sectionRequest == .sessions)
        model.openSessions(chip: .endedOnLimit, sessionIDs: ["claude|old"])
        model.sessionQuery.project = .folder("/tmp/app")
        model.openSessions(on: now)
        #expect(model.sessionQuery.project == .all)
        #expect(model.sessionQuery.day == model.activity.calendar.startOfDay(for: now))
        #expect(model.sessionQuery.chip == nil && model.sessionQuery.exact == nil)
    }

    /// Navigation within an already-open Sessions screen replaces the chip and exact list from its previous route.
    @Test(arguments: ["project", "day", "session"])
    func aNewRouteReplacesEarlierRecordFilters(_ route: String) async throws {
        let model = FinderFixtures.model(finder: RecordingFinder())
        let date = Date()
        let yesterday = try #require(Calendar.current.date(byAdding: .day, value: -1, to: date))
        var previous = ActivityFixtures.record("previous", at: yesterday, project: "/work/old")
        previous.endings = [TurnEnding(kind: .limit, record: 1)]
        let wanted = ActivityFixtures.record("wanted", at: date, project: "/code/app")
        let second = ActivityFixtures.record("second", at: date, project: "/code/app")
        model.sessions.sessions = [previous, wanted, second]
        model.sessions.indexedAt = date
        model.lastRefresh = date
        model.rebuildCoverage()
        model.openSessions(chip: .endedOnLimit, sessionIDs: [previous.id], label: "Earlier list")
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 1100, height: 760))
        defer { window.close() }
        func table(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView, table.tableColumns.count > 5 { return table }
            return view.subviews.compactMap(table).first
        }
        func settle(rows: Int) async throws {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if table(host)?.numberOfRows == rows { return }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await settle(rows: 1)
        #expect(table(host)?.numberOfRows == 1)
        switch route {
        case "project": model.openSessions(in: wanted.projectPath)
        case "day": model.openSessions(on: date)
        default: model.openSession(id: wanted.id)
        }
        let expected = route == "session" ? 3 : 2
        try await settle(rows: expected)
        #expect(table(host)?.numberOfRows == expected, "the new route must not intersect the earlier limit/list filters")
        #expect(!AXTree.words(in: host).contains { $0.contains("Earlier list") })
    }

    @Test func visibleResumeActionCopiesTheQuotedCommand() async throws {
        let finder = RecordingFinder()
        let model = FinderFixtures.model(finder: finder)
        let session = ActivityFixtures.record("s1", at: now, project: "/code/my project's app",
                                              resume: "claude --resume s1")
        let (window, host) = RightClick.host(SessionResumeButton(session: session).environmentObject(model),
                                             size: NSSize(width: 300, height: 70))
        defer { window.close() }
        for _ in 0..<60 where !AXTree.contains("Copy resume command", in: host) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(AXTree.press("Copy resume command", in: host))
        #expect(finder.copied == [SessionResume.line(projectPath: session.projectPath, command: "claude --resume s1")])
        #expect(model.actionNotice == SessionResume.copiedNotice)
    }

    @Test func projectRouteShowsTheVisibleSearchAndOnlyItsSessions() async throws {
        let model = FinderFixtures.model(finder: RecordingFinder())
        model.sessions.sessions = [ActivityFixtures.record("wanted", at: now, project: "/code/app"),
                                   ActivityFixtures.record("elsewhere", at: now, project: "/work/app")]
        model.sessions.indexedAt = now
        model.lastRefresh = now
        model.openSessions(in: "/code/app")
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 1100, height: 760))
        defer { window.close() }
        func tables(_ view: NSView) -> [NSTableView] {
            ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables)
        }
        for _ in 0..<60 where tables(host).first?.numberOfRows != 1 {
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
        }
        let words = AXTree.words(in: host)
        #expect(words.contains("Search sessions"))
        #expect(words.contains("Search conversations"))
        #expect(tables(host).first?.numberOfRows == 1)
        #expect(model.sessionQuery.project == .folder("/code/app"))
        #expect(AXTree.press("Clear scope", in: host))
        for _ in 0..<60 where tables(host).first?.numberOfRows != 2 {
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
        }
        #expect(tables(host).first?.numberOfRows == 2)
    }
}
