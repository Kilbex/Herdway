import AppKit
import SwiftUI
import Testing
@testable import Herdway

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct SessionQueryRelationshipTests {
    private func model(_ records: [SessionRecord]) -> AppModel {
        let model = FinderFixtures.model(finder: RecordingFinder())
        model.sessions.sessions = records
        model.sessions.indexedAt = Date()
        model.lastRefresh = Date()
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.rebuildCoverage()
        return model
    }

    private func table(_ view: NSView) -> NSTableView? {
        if let table = view as? NSTableView, table.tableColumns.count > 5 { return table }
        return view.subviews.compactMap(table).first
    }

    private func settle(_ host: NSView, until predicate: () -> Bool) async throws {
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func capture(_ window: NSWindow, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #require(Snapshotter.capture(window)).write(to: directory.appending(path: name + ".png"))
    }

    private final class Navigation: ObservableObject {
        @Published var showsSessions = true
    }

    private struct ReturnHarness: View {
        @ObservedObject var navigation: Navigation
        var body: some View {
            if navigation.showsSessions { SessionsView() }
            else { Text("Another section") }
        }
    }

    @Test func everyConditionSortAndSelectionSurvivesLeavingAndReturning() async throws {
        let now = Date()
        var wanted = ActivityFixtures.record("wanted", agent: .codex, at: now, project: "/work/app")
        wanted.title = "Wanted conversation"
        wanted.commandCounts = ["gitPushForce": 1]
        var second = wanted
        second.sessionId = "second"; second.title = "Wanted second"
        let model = model([second, wanted, ActivityFixtures.record("elsewhere", at: now)])
        let query = SessionQuery(search: "Wanted", agent: .codex, project: .folder("/work/app"),
            chip: .commandsWorthALook, day: Calendar.current.startOfDay(for: now), hideChildRuns: false,
            showEmpty: true, exact: .init(ids: [wanted.id, second.id], label: "Chosen conversations"),
            sortOrder: [KeyPathComparator(\SessionRecord.title)], source: "Doctor")
        model.openSessions(query, reveal: wanted.id)
        let navigation = Navigation()
        let (window, host) = RightClick.host(ReturnHarness(navigation: navigation).environmentObject(model),
                                            size: NSSize(width: 1300, height: 850))
        defer { window.close() }
        try await settle(host) { table(host)?.numberOfRows == 2 }
        try #require(table(host)?.numberOfRows == 2)
        navigation.showsSessions = false
        try await settle(host) { table(host) == nil }
        try #require(table(host) == nil, "the Sessions view was actually removed")
        navigation.showsSessions = true
        try await settle(host) { table(host)?.numberOfRows == 2 && table(host)?.selectedRow == 0 }
        #expect(model.sessionQuery == query)
        #expect(model.sessionSelection == wanted.id)
        #expect(table(host)?.selectedRow == 0, "the saved sort and selection both reach the native table")
        #expect(AXTree.contains(query.routeLabel!, in: host))
        try capture(window, name: "sessions-retained-query")
        #expect(self.model([]).sessionQuery == SessionQuery(), "a new app model starts with the default list")
    }

    @Test func projectAndChipPresetShowsTheirIntersectionAndItsSource() async throws {
        let now = Date()
        var wanted = ActivityFixtures.record("wanted", at: now, project: "/work/app")
        wanted.commandCounts = ["gitPushForce": 1]
        var otherProject = wanted; otherProject.sessionId = "other"; otherProject.projectPath = "/work/other"
        let ordinary = ActivityFixtures.record("ordinary", at: now, project: "/work/app")
        let model = model([wanted, otherProject, ordinary])
        model.openSessions(chip: .commandsWorthALook, project: "/work/app", source: "Doctor")
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 1300, height: 760))
        defer { window.close() }
        try await settle(host) { table(host)?.numberOfRows == 1 }
        #expect(table(host)?.numberOfRows == 1)
        #expect(AXTree.contains("From Doctor: Project: app · Commands worth a look", in: host))
        #expect(AXTree.press("Clear scope", in: host))
        try await settle(host) { table(host)?.numberOfRows == 2 }
        #expect(model.sessionQuery.chip == .commandsWorthALook)
        #expect(model.sessionQuery.routeLabel == "From Doctor: Commands worth a look")
        #expect(table(host)?.numberOfRows == 2)
    }

    @Test func emptyStateNamesConditionsAndClearsOnlyTheRequestedOne() async throws {
        let record = ActivityFixtures.record("a", agent: .codex, at: Date(), project: "/work/app")
        let model = model([record])
        model.openSessions(SessionQuery(search: "absent", agent: .claude, project: .folder("/work/app")))
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 1100, height: 760))
        defer { window.close() }
        try await settle(host) { AXTree.contains("Clear Text: “absent”", in: host) }
        try capture(window, name: "sessions-named-empty-state")
        #expect(AXTree.press("Clear Text: “absent”", in: host))
        #expect(model.sessionQuery.search.isEmpty)
        #expect(model.sessionQuery.agent == .claude && model.sessionQuery.project == .folder("/work/app"))
        try await settle(host) { AXTree.contains("Clear Agent: Claude Code", in: host) }
        #expect(AXTree.press("Clear Agent: Claude Code", in: host))
        try await settle(host) { table(host)?.numberOfRows == 1 }
        #expect(table(host)?.numberOfRows == 1)
        #expect(model.sessionQuery.project == .folder("/work/app"))
    }

    @Test func singleSessionRouteClearsEveryFilterAndRevealsEmptySpawnedRuns() {
        var child = ActivityFixtures.record("child", at: Date())
        child.parentSessionId = "parent"
        child.turns = 0; child.userMessages = 0; child.usage = TokenUsage()
        child.toolCalls = [:]; child.firstPrompt = ""; child.costEstimate = nil
        child.models = []; child.transcriptFullyParsed = true
        #expect(child.isEmptyRun)
        let model = model([child])
        model.openSessions(SessionQuery(search: "hidden", agent: .codex, project: .noProject,
            chip: .endedOnLimit, day: .distantPast, exact: .init(ids: [], label: "Old list")))
        model.openSession(id: child.id)
        #expect(model.sessionSelection == child.id)
        #expect(model.sessionQuery.search.isEmpty && model.sessionQuery.agent == nil)
        #expect(model.sessionQuery.project == .all && model.sessionQuery.day == nil)
        #expect(model.sessionQuery.chip == nil && model.sessionQuery.exact == nil)
        #expect(!model.sessionQuery.hideChildRuns)
        #expect(model.sessionQuery.showEmpty)
        #expect(model.actionNotice?.contains("Text: “hidden”") == true)
        #expect(model.actionNotice?.contains("Spawned runs hidden") == true)
    }

    @Test func returningWithTextDoesNotStartATranscriptSearch() async throws {
        let transcript = SaidFixtures.write([SaidFixtures.claudeReply("A secretneedle appears only in the reply")])
        var record = try #require(ClaudeTranscripts.parse(transcript))
        record.title = "Ordinary title"; record.firstPrompt = "Ordinary request"
        let model = model([record])
        model.sessionQuery.search = "secretneedle"
        let navigation = Navigation()
        let (window, host) = RightClick.host(ReturnHarness(navigation: navigation).environmentObject(model),
                                            size: NSSize(width: 1300, height: 850))
        defer { window.close() }
        try await settle(host) { AXTree.contains("No matching sessions", in: host) }
        #expect(AXTree.press("Search conversations", in: host))
        try await settle(host) { table(host)?.numberOfRows == 1 }
        try #require(table(host)?.numberOfRows == 1, "the explicit search found reply-only text")
        navigation.showsSessions = false
        try await settle(host) { table(host) == nil }
        navigation.showsSessions = true
        try await settle(host) { AXTree.contains("No matching sessions", in: host) }
        #expect(model.sessionQuery.search == "secretneedle")
        #expect(AXTree.contains("No matching sessions", in: host), "returning filters titles without reading transcripts again")
        #expect(AXTree.press("Search conversations", in: host))
        try await settle(host) { table(host)?.numberOfRows == 1 }
        #expect(table(host)?.numberOfRows == 1)
        model.openSession(id: record.id)
        try await settle(host) { model.sessionSelection == record.id && model.sessionQuery.search.isEmpty }
        #expect(model.sessionSelection == record.id, "a direct route must survive ending the previous transcript search")
    }

    @Test func returningDropsASelectionThatNoLongerMatches() async throws {
        var record = ActivityFixtures.record("moved", at: Date(), project: "/work/old")
        let model = model([record])
        model.openSessions(SessionQuery(project: .folder("/work/old")), reveal: record.id)
        let navigation = Navigation()
        let (window, host) = RightClick.host(ReturnHarness(navigation: navigation).environmentObject(model),
                                            size: NSSize(width: 1300, height: 850))
        defer { window.close() }
        try await settle(host) { table(host)?.numberOfRows == 1 }
        navigation.showsSessions = false
        try await settle(host) { table(host) == nil }
        record.projectPath = "/work/new"
        var index = model.sessions; index.sessions = [record]
        _ = await model.publishSessionIndex(index, revision: 1)
        navigation.showsSessions = true
        try await settle(host) { model.sessionSelection == nil }
        #expect(model.sessionSelection == nil)
        #expect(model.sessionQuery.project == .folder("/work/old"))
    }

    @Test func originsAndReverseListsNavigateThroughAccessibleButtons() async throws {
        let now = Date()
        let parent = ActivityFixtures.record("parent", at: now)
        var branch = ActivityFixtures.record("branch", at: now)
        branch.branchedFrom = SessionOrigin(agent: .claude, sessionID: parent.sessionId, messageID: "m2")
        var child = ActivityFixtures.record("child", at: now)
        child.parentSessionId = parent.sessionId
        var grandchild = ActivityFixtures.record("grandchild", at: now)
        grandchild.parentSessionId = child.sessionId
        let model = model([parent, branch, child, grandchild])
        let (window, host) = RightClick.host(VStack {
            SessionRelationshipLinks(session: branch)
            SessionRelationshipLinks(session: child)
            SessionRelationshipLinks(session: parent)
        }.environmentObject(model), size: NSSize(width: 600, height: 400))
        defer { window.close() }
        let suffix = RecentSessions.title(parent) + " · " + Format.shortDate(parent.startedAt)
        try await settle(host) { AXTree.contains("Branched from: " + suffix, in: host) }
        try capture(window, name: "session-relationship-links")
        #expect(AXTree.press("Branched from: " + suffix, in: host))
        #expect(model.sessionSelection == parent.id)
        #expect(AXTree.press("Spawned by: " + suffix, in: host))
        #expect(model.sessionSelection == parent.id)
        #expect(AXTree.press("Open 1 branch of " + RecentSessions.title(parent), in: host))
        #expect(model.sessionQuery.exact?.ids == [branch.id])
        #expect(model.sessionQuery.exact?.includeDescendants == false)
        #expect(AXTree.press("Open 1 run of " + RecentSessions.title(parent), in: host))
        #expect(model.sessionQuery.exact?.ids == [child.id], "direct runs exclude grandchildren")
        #expect(!model.sessionQuery.hideChildRuns && model.sessionQuery.showEmpty)
    }

    @Test func missingAndSelfOriginsNeverShowBareIDsOrInventAReason() async throws {
        var record = ActivityFixtures.record("self", at: Date())
        record.parentSessionId = record.sessionId
        record.branchedFrom = SessionOrigin(agent: .claude, sessionID: "private-missing-id")
        let model = model([record])
        let (window, host) = RightClick.host(SessionRelationshipLinks(session: record).environmentObject(model),
                                            size: NSSize(width: 420, height: 240))
        defer { window.close() }
        try await settle(host) { AXTree.words(in: host).contains { $0.contains("not in the indexed history") } }
        let words = AXTree.words(in: host).joined(separator: " ")
        #expect(words.contains("not in the indexed history"))
        #expect(!words.contains("private-missing-id") && !words.contains("Spawned by"))
        #expect(model.sessionRelationships.runs.isEmpty)
    }

    @Test func originsSurviveCacheRoundTripAndAreScopedToTheirAgent() throws {
        var a = ActivityFixtures.record("a", at: Date())
        a.branchedFrom = SessionOrigin(agent: .claude, sessionID: "same-id", messageID: "last-copied-message")
        var b = ActivityFixtures.record("b", agent: .codex, at: Date())
        b.parentSessionId = "same-id"
        let decoded = try JSONDecoder().decode([SessionRecord].self, from: JSONEncoder().encode([a, b]))
        #expect(decoded == [a, b])
        let relationships = SessionRelationships.build(decoded)
        #expect(relationships.branches["claude|same-id"] == [a.id])
        #expect(relationships.branches["codex|same-id"] == nil)
        #expect(relationships.runs["codex|same-id"] == [b.id])
        #expect(relationships.runs["claude|same-id"] == nil)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(a)) as? [String: Any])
        json.removeValue(forKey: "branchedFrom")
        let old = try JSONDecoder().decode(SessionRecord.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.branchedFrom == nil)
    }

    @Test func claudeKeepsTheLastCopiedMessageAndIgnoresNestedExamplesAndSelfLinks() throws {
        let prefix = [
            #"{"type":"user","sessionId":"branch","forkedFrom":{"sessionId":"grandparent","messageUuid":"m1"},"message":{"content":"Inherited"}}"#,
            #"{"type":"user","sessionId":"branch","forkedFrom":{"sessionId":"parent","messageUuid":"m2"},"message":{"content":"Inherited"}}"#,
            #"{"type":"user","sessionId":"branch","forkedFrom":{"sessionId":"parent","messageUuid":"branch-point"},"message":{"content":"Inherited"}}"#,
        ]
        let own = #"{"type":"user","sessionId":"branch","cwd":"/fixture","message":{"content":"Own request","example":{"forkedFrom":{"sessionId":"example","messageUuid":"fake"}}}}"#
        let path = SaidFixtures.write(prefix + [own], "branch.jsonl")
        let record = try #require(ClaudeTranscripts.parse(path))
        #expect(record.branchedFrom == SessionOrigin(agent: .claude, sessionID: "parent", messageID: "branch-point"))
        #expect(record.userMessages == 1 && record.firstPrompt == "Own request")
        let selfPath = SaidFixtures.write([
            #"{"type":"user","sessionId":"self","forkedFrom":{"sessionId":"self","messageUuid":"m"},"message":{"content":"Inherited"}}"#
        ], "self.jsonl")
        #expect(try #require(ClaudeTranscripts.parse(selfPath)).branchedFrom == nil)
    }

    @Test func codexSelfLinksDoNotBecomeRelationships() throws {
        let path = SaidFixtures.write([
            #"{"type":"session_meta","payload":{"id":"self","parent_thread_id":"self","forked_from_id":"self","cwd":"/fixture"}}"#
        ], "self-codex.jsonl")
        let record = try #require(CodexSessions.record(for: RoundFourFixtures.thread(path, id: "self", title: "Self")))
        #expect(record.branchedFrom == nil && record.parentSessionId == nil)
        #expect(SessionRelationships.build([record]).branches.isEmpty)
    }

    @Test func reverseRelationshipsScaleAcrossThreeThousandRecords() {
        func records(_ count: Int) -> [SessionRecord] {
            (0..<count).map { i in
                var record = ActivityFixtures.record("r\(i)", at: Date(timeIntervalSince1970: 1_800_000_000))
                if i > 0 {
                    record.parentSessionId = "r\(i - 1)"
                    record.branchedFrom = SessionOrigin(agent: .claude, sessionID: "r0")
                }
                return record
            }
        }
        let small = records(300), large = records(3_000)
        func measured(_ records: [SessionRecord]) -> Double {
            (0..<3).map { _ in
                let start = Date()
                for _ in 0..<10 {
                    let result = SessionRelationships.build(records)
                    #expect(result.branches["claude|r0"]?.count == records.count - 1)
                    #expect(result.runs.count == records.count - 1)
                }
                return Date().timeIntervalSince(start)
            }.min()!
        }
        _ = SessionRelationships.build(large)
        let little = measured(small), big = measured(large)
        print("SESSION_RELATIONSHIPS 300=\(little)s 3000=\(big)s ratio=\(big / little), ten builds per sample")
        #expect(big < max(0.05, little * 35), "10× input must not approach quadratic 100× time")
    }
}
