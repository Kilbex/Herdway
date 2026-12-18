import AppKit
import SwiftUI
import Testing
@testable import Herdway

private enum OrganizationFixtures {
    static let generated = "/fixture/Documents/Codex/2026-10-22/short-name"
    static let workspace = "/fixture/work/Atlas"
    static func record(_ id: String, cwd: String = generated, parent: String? = nil, empty: Bool = false) -> SessionRecord {
        var record = ActivityFixtures.record(id, agent: .codex, at: Date(), project: cwd, parent: parent, empty: empty)
        record.title = "Plan a quieter workspace"
        record.resumeCommand = "codex resume \(id)"
        record.costEstimate = 0.25
        return record
    }
    static func metadata(_ object: [String: Any]) throws -> CodexProjectAssociations {
        CodexProjectAssociations.decode(try JSONSerialization.data(withJSONObject: object))
    }
    static func folderless(_ ids: [String]) throws -> CodexProjectAssociations {
        try metadata(["projectless-thread-ids": ids,
                      "thread-projectless-output-directories": Dictionary(uniqueKeysWithValues: ids.map { ($0, generated + "/outputs") })])
    }
    static func assemble(_ records: [SessionRecord], trusted: [String] = [], managed: Set<String> = [],
                         registered: Set<String>? = nil) -> [ProjectRecord] {
        var index = SessionIndex(); index.sessions = records
        index.managedProjectPaths = managed
        index.registeredCodexProjectPaths = registered
        let config = trusted.map { "[projects.\"\($0)\"]\ntrust_level = \"trusted\"" }.joined(separator: "\n")
        return ProjectAssembler.assemble(inventory: Inventory(), sessions: index, includeTemporary: true,
            claude: ClaudeConfig(home: URL(fileURLWithPath: "/fixture"), userSettingsPath: "/fixture/settings", userSettings: [:]),
            codex: CodexConfig(home: URL(fileURLWithPath: "/fixture"), configPath: "/fixture/config", text: config))
    }
}

@Suite(.sandboxedWrites)
struct ProjectOrganizationTests {
    private typealias F = OrganizationFixtures

    @Test func projectlessStorageDoesNotBecomeAProjectEvenWhenAutoTrusted() throws {
        let original = F.record("chat")
        let resolved = try F.folderless(["chat", "not-on-this-machine"]).applying(to: [original], previous: [])
        let record = try #require(resolved.first)
        #expect(record.effectiveProjectAssociation.location == .noProject)
        #expect(record.title == original.title && record.projectPath == original.projectPath)
        #expect(record.usage == original.usage && record.costEstimate == original.costEstimate)
        #expect(DiskLocation.project(of: record, in: [])?.path == original.projectPath)
        #expect(SessionResume.line(projectPath: record.projectPath, command: record.resumeCommand!) ==
                SessionResume.line(projectPath: original.projectPath, command: original.resumeCommand!))
        #expect(F.assemble(resolved, trusted: [F.generated]).isEmpty)
        #expect(SessionProjectScope.noProject.conversationCount(in: resolved) == 1)
        #expect(SessionProjectOption.build(resolved).isEmpty)
        let encoded = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(SessionRecord.self, from: encoded) == record)
    }

    @Test func projectlessInARealFolderDoesNotHideThatIndependentProject() throws {
        let records = [F.record("chat", cwd: F.workspace), F.record("work", cwd: F.workspace)]
        let resolved = try F.metadata(["projectless-thread-ids": ["chat"]]).applying(to: records, previous: [])
        let project = try #require(F.assemble(resolved).first)
        #expect(project.path == F.workspace && project.agents[.codex]?.sessions == 1)
        #expect(project.agents[.codex]?.usage == records[1].usage)
        #expect(resolved[0].effectiveProjectAssociation.location == .noProject)
        #expect(resolved[1].associatedProjectPath == F.workspace)
    }

    @Test func sharedAndAccountScopedOutputMapsKeepEveryConfirmedWorkspace() throws {
        let key = "thread-projectless-output-directories"
        let metadata = try F.metadata([
            key: ["shared": "/legacy/outputs", "overlap": "/first/outputs"],
            "electron-owner-value:\(key):alpha": ["overlap": "/second/outputs", "a": "/alpha/outputs"],
            "electron-owner-value:\(key):beta": ["b": "/beta/outputs", "shared": "/legacy/outputs"],
            "electron-owner-value:thread-workspace-root-hints:beta": ["hint-only": "/real/outputs"]
        ])
        #expect(metadata.managedPaths == ["/legacy", "/first", "/second", "/alpha", "/beta"])
        let ids = ["a", "b", "overlap", "shared"]
        let resolved = metadata.applying(to: ids.map { F.record($0) } + [F.record("hint-only", cwd: "/real")], previous: [])
        #expect(SessionProjectScope.noProject.conversationCount(in: resolved) == ids.count)
        #expect(resolved.last?.associatedProjectPath == "/real")
        #expect(F.assemble(resolved, trusted: Array(metadata.managedPaths), managed: metadata.managedPaths).map(\.path) == ["/real"])
    }

    @Test func orphanedTrustEntriesRequireTheEntireSplitLayoutAndNoIndependentProject() throws {
        let root = TestSandbox.tempDirectory("codex-project-storage")
        func workspace(_ name: String, under directory: String = "custom/2026-07-10") throws -> String {
            let url = root.appending(path: directory).appending(path: name)
            for child in ["work", "outputs"] {
                try FileManager.default.createDirectory(at: url.appending(path: child), withIntermediateDirectories: true)
            }
            return ProjectAssembler.normalize(url.path)
        }
        let mapped = try workspace("mapped")
        let orphan = try workspace("forgotten-chat")
        let truncated = try workspace(String(repeating: "a", count: 79) + "-")
        let registered = try workspace("registered")
        let independent = try workspace("ordinary-session")
        let repository = try workspace("repo")
        let partial = try workspace("partial")
        let unrelated = try workspace("unrelated", under: "another/2026-07-10")
        let undated = try workspace("ordinary", under: "custom/team")
        try FileManager.default.createDirectory(atPath: repository + "/.git", withIntermediateDirectories: false)
        try FileManager.default.removeItem(atPath: partial + "/outputs")
        try Data().write(to: URL(fileURLWithPath: orphan + "/.DS_Store"))
        let keep: Set<String> = [registered, independent, repository, partial, unrelated, undated]
        let trusted = Array(keep.union([orphan, truncated, mapped]))
        let records = [F.record("cli", cwd: independent)]
        #expect(Set(F.assemble(records, trusted: trusted, managed: [mapped], registered: [registered]).map(\.path)) == keep)
        #expect(F.assemble([], trusted: [orphan], managed: [mapped]).map(\.path) == [orphan],
                "An unavailable registry cannot establish a trust-only workspace")
        try Data().write(to: URL(fileURLWithPath: orphan + "/README.md"))
        #expect(F.assemble([], trusted: [orphan], managed: [mapped], registered: []).map(\.path) == [orphan],
                "Re-evaluate an unmapped workspace when its contents change")
    }

    @Test func oldOutputFoldersDoNotReturnAsProjectsOutsideTheHistoryWindow() throws {
        #expect(F.assemble([], trusted: [F.generated], managed: [F.generated]).isEmpty)
        #expect(SessionProjectScope.noProject.conversationCount(in: []) == 0, "storage evidence creates no phantom conversations")
        let real = F.record("independent", cwd: F.generated)
        #expect(F.assemble([real], trusted: [F.generated], managed: [F.generated]).map(\.path) == [F.generated])
        var index = SessionIndex(); index.managedProjectPaths = [F.generated]
        let bytes = try #require(SessionIndexer.encodeCache(index))
        #expect(try JSONDecoder().decode(SessionIndex.self, from: bytes).managedProjectPaths == [F.generated])
    }

    @Test func legacyAndMigratedMembershipResolveWithoutAThreadProjectID() throws {
        let metadata = try F.metadata([
            "thread-project-assignments": ["chat": ["projectKind": "local", "projectId": "legacy"]],
            "app-server-project-id-by-legacy-project-id-by-host": ["local": ["legacy": "current"]],
            "local-projects": ["current": ["id": "current", "rootPaths": ["/private/tmp/Atlas/"]]]
        ])
        let association = metadata.resolve(F.record("chat"))
        #expect(association.location == .folder("/tmp/Atlas") && association.evidence == .membership)
        #expect(!association.isStale)
    }

    @Test(arguments: ["dangling", "multiple", "remote", "conflicting", "duplicate-alias", "invalid-output"])
    func ambiguousEvidenceStaysUnknown(_ kind: String) throws {
        var object: [String: Any] = ["thread-project-assignments": ["chat": ["projectKind": "local", "projectId": "one"]]]
        if kind != "dangling" {
            object["local-projects"] = ["one": ["id": "one", "rootPaths": kind == "multiple" ? ["/work/a", "/work/b"] : ["/work/a"]]]
        }
        if kind == "remote" { object["thread-project-membership-host-ids"] = ["chat": "remote-host"] }
        if kind == "conflicting" { object["projectless-thread-ids"] = ["chat"] }
        if kind == "duplicate-alias" {
            object["local-projects"] = ["one": ["id": "one", "rootPaths": ["/work/a"]],
                                        "alias": ["id": "one", "rootPaths": ["/work/b"]]]
        }
        if kind == "invalid-output" {
            object = ["thread-projectless-output-directories": ["chat": "unsupported-relative-path"]]
        }
        let association = try F.metadata(object).resolve(F.record("chat"))
        #expect(association.location == .unknown && association.issue != nil)
        #expect(!SessionProjectScope.noProject.contains({ var r = F.record("chat"); r.projectAssociation = association; return r }()))
    }

    @Test func unmarkedThreadsInCorroboratedStorageAreNotInventedProjects() throws {
        let metadata = try F.folderless(["chat"])
        let resolved = metadata.applying(to: [F.record("chat"), F.record("unmarked")], previous: [])
        #expect(resolved[1].effectiveProjectAssociation.location == .unknown)
        #expect(F.assemble(resolved, trusted: [F.generated]).isEmpty)
        // A genuine registered root wins over coinciding with another thread's output storage.
        var registered = metadata
        registered.registeredPaths.insert(F.generated)
        #expect(registered.resolve(F.record("unmarked")).path == F.generated)
    }

    @Test(arguments: ["/tmp/ordinary", "/private/tmp/ordinary/", "/fixture/home", "/missing/workspace", "/fixture/Documents/Codex/2026-10-22/unmarked"])
    func ordinaryFoldersAreNeverClassifiedByTheirNamesOrExistence(_ path: String) {
        let association = CodexProjectAssociations().resolve(F.record("ordinary", cwd: path))
        #expect(association.path == ProjectAssembler.normalize(path))
        #expect(association.evidence == .workingDirectory)
    }

    @Test func metadataFailuresRetainLastGoodAssociationAndStorageEvidence() throws {
        let original = F.record("chat")
        let before = try #require(F.folderless(["chat"]).applying(to: [original], previous: []).first)
        for state in [CodexProjectAssociations.ReadState.unreadable, .unsupported, .missing, .absent] {
            let metadata = CodexProjectAssociations(globalState: state)
            let after = try #require(metadata.applying(to: [original], previous: [before]).first)
            #expect(after.effectiveProjectAssociation.location == .noProject)
            #expect(after.effectiveProjectAssociation.isStale && after.effectiveProjectAssociation.issue != nil)
            #expect(F.assemble([after], trusted: [F.generated]).isEmpty)
        }
        let unknown = CodexProjectAssociations(globalState: .unreadable).resolve(original)
        #expect(unknown.location == .unknown)
        var partial = try F.folderless(["chat"])
        partial.databaseState = .unreadable
        let staleCwd = partial.resolve(original, previous: .workingDirectory(F.generated))
        #expect(staleCwd.location == .unknown && staleCwd.managedWorkingDirectory)
        #expect(CodexProjectAssociations.decode(Data("[]".utf8)).globalState == .unsupported)
        let removed = try F.metadata(["projectless-thread-ids": [String]()]).applying(to: [original], previous: [before])
        #expect(removed[0].effectiveProjectAssociation.location == .unknown)
        #expect(removed[0].effectiveProjectAssociation.managedWorkingDirectory)
        var moved = original; moved.projectPath = F.workspace
        let refreshed = try F.metadata(["projectless-thread-ids": [String]()]).applying(to: [moved], previous: [before])
        #expect(refreshed[0].associatedProjectPath == F.workspace)
        #expect(!refreshed[0].effectiveProjectAssociation.managedWorkingDirectory)
    }

    @Test func descendantsInheritOrganizationWithoutChangingWorkingDirectoriesOrTotals() throws {
        var root = F.record("root")
        root.projectAssociation = try F.folderless(["root"]).resolve(root)
        let child = F.record("child", cwd: "/tmp/child", parent: "root")
        let grandchild = F.record("grandchild", cwd: "/tmp/grandchild", parent: "child")
        var independent = F.record("own", cwd: "/tmp/own", parent: "root")
        independent.projectAssociation = ProjectAssociation(location: .folder(F.workspace), evidence: .membership)
        var conflict = F.record("conflict", cwd: "/tmp/conflict", parent: "root")
        conflict.projectAssociation = ProjectAssociation(location: .unknown, evidence: .membership, issue: "Conflicting membership")
        let original = [root, child, grandchild, independent, conflict]
        let resolved = SessionIndexer.rollUpChildren(original)
        #expect(resolved.map(\.projectPath) == original.map(\.projectPath))
        #expect(resolved.map(\.usage) == original.map(\.usage))
        #expect(resolved.map(\.costEstimate) == original.map(\.costEstimate))
        #expect(resolved[1].effectiveProjectAssociation.location == .noProject)
        #expect(resolved[2].effectiveProjectAssociation.location == .noProject)
        #expect(resolved[3].associatedProjectPath == F.workspace)
        #expect(resolved[4].effectiveProjectAssociation.location == .unknown)
        #expect(resolved[0].childCount == 4)
        #expect(SessionProjectScope.noProject.conversationCount(in: resolved) == 1)
        #expect(SessionIndexer.rollUpChildren(resolved) == resolved)
        #expect(SessionIndexer.rollUpChildren([resolved[1]])[0].associatedProjectPath == "/tmp/child")
    }

    @Test func scopesShareCountsRowsAndTranscriptCandidates() throws {
        let originals = [F.record("chat"), F.record("empty", empty: true), F.record("child", parent: "chat"),
                         F.record("folder", cwd: F.workspace), F.record("unknown", cwd: "")]
        let resolved = SessionIndexer.rollUpChildren(try F.folderless(["chat", "empty"]).applying(to: originals, previous: []))
        let rows = SessionsView.rowSet(resolved, search: "", agent: nil, hideChildRuns: true, showEmpty: false, sortOrder: [], scope: .noProject)
        let scope = SessionsView.searchScope(resolved, agent: nil, hideChildRuns: true, showEmpty: false, scope: .noProject)
        #expect(rows.rows.map(\.sessionId) == ["chat"] && rows.folded == 1)
        #expect(scope.sessions.map(\.sessionId) == rows.rows.map(\.sessionId))
        #expect(SessionProjectScope.noProject.conversationCount(in: resolved) == rows.rows.count)
        #expect(SessionProjectScope.all.conversationCount(in: resolved) == 3)
        #expect(SessionProjectScope.unknown.conversationCount(in: resolved) == 1)
        #expect(SessionProjectOption.build(resolved).map(\.path) == [F.workspace])
        #expect(SessionsView.keepsSelection(resolved[0].id, rows: rows.rows, searchScope: nil, findings: [:]))
    }

    @Test func scansRefreshAssociationWithoutReparsingAndDetailsKeepIt() async throws {
        let home = SessionDetailReadTests.Home()
        try home.write()
        let file = home.codex.appending(path: ".codex-global-state.json")
        try Data(#"{"projectless-thread-ids":["parent","archive"],"thread-projectless-output-directories":{"archive":"/fixture/archive/outputs"}}"#.utf8).write(to: file)
        let indexer = home.indexer()
        let first = await indexer.pass(previous: SessionIndex(), historyDays: 90, progress: { _ in })
        let original = try #require(first.index.sessions.first)
        #expect(original.effectiveProjectAssociation.location == .noProject)
        #expect(first.index.sessions.count == 1 && first.index.managedProjectPaths == ["/fixture/archive"])
        try home.sql("""
            ALTER TABLE threads ADD COLUMN project_id TEXT;
            CREATE TABLE projects(id TEXT PRIMARY KEY);
            CREATE TABLE project_roots(project_id TEXT, path TEXT);
            INSERT INTO projects VALUES ('project');
            INSERT INTO project_roots VALUES ('project', '/fixture/work/Atlas');
            UPDATE threads SET project_id = 'project';
            """)
        try Data(#"{"projectless-thread-ids":[]}"#.utf8).write(to: file)
        let second = await indexer.pass(previous: first.index, historyDays: 90, progress: { _ in })
        let updated = try #require(second.index.sessions.first)
        #expect(second.reindexed == 0 && second.reused == 1)
        #expect(updated.associatedProjectPath == F.workspace)
        #expect(updated.projectPath == original.projectPath && updated.title == original.title)
        #expect(updated.usage == original.usage && updated.costEstimate == original.costEstimate)
        let cached = await home.indexer().loadCache()
        #expect(cached?.sessions.first?.projectAssociation == updated.projectAssociation)
        #expect(cached?.managedProjectPaths == ["/fixture/archive"], "known storage survives removal of its per-thread mapping")
        let details = await indexer.loadDetails(for: updated, previous: second.index, progress: { _ in })
        guard case .loaded(let detailed, _, _) = details else { Issue.record("Detail read failed"); return }
        #expect(detailed.sessions.first?.associatedProjectPath == F.workspace)
        #expect(detailed.sessions.first?.fileEdits?["/work/app/Sources/A.swift"] != nil)
        try Data("broken metadata".utf8).write(to: file)
        let failed = await indexer.pass(previous: detailed, historyDays: 90, progress: { _ in })
        #expect(failed.index.sessions.first?.associatedProjectPath == F.workspace)
        #expect(failed.index.sessions.first?.projectAssociation?.isStale == true)
        #expect(failed.index.managedProjectPaths == ["/fixture/archive"])
        try Data(#"{"local-projects":{"archive-project":{"id":"archive-project","rootPaths":["/fixture/archive"]}},"projectless-thread-ids":[]}"#.utf8).write(to: file)
        let registered = await indexer.pass(previous: failed.index, historyDays: 90, progress: { _ in })
        #expect(registered.index.managedProjectPaths.isEmpty, "explicit registration retires old storage evidence")
    }

    @Test func sqliteMigrationRepairsCachedProjectsAndTracksLaterReassignments() async throws {
        let home = SessionDetailReadTests.Home()
        try home.write()
        // The JSON snapshot stays on disk after migration. Its assignment deliberately disagrees with SQLite.
        try Data(#"{"thread-project-assignments":{"parent":{"projectId":"old","projectKind":"local"}},"local-projects":{"old":{"id":"old","rootPaths":["/old"]}}}"#.utf8)
            .write(to: home.codex.appending(path: ".codex-global-state.json"))
        let indexer = home.indexer()
        let old = await indexer.pass(previous: SessionIndex(), historyDays: 90, progress: { _ in })
        #expect(old.index.sessions.first?.associatedProjectPath == "/old")
        let db = home.codex.appending(path: ".codex-global-state.sqlite")
        try home.sql("""
            CREATE TABLE settings(scope TEXT, key TEXT, value TEXT, PRIMARY KEY(scope,key));
            INSERT INTO settings VALUES
              ('global','electron-owner-value:thread-projectless-output-directories:owner','{"parent":"/work/app/outputs","expired":"/expired/outputs"}'),
              ('atom','projectless-thread-ids','["unrelated"]'),
              ('global','unrelated-key','unread content');
            """, at: db)
        let fixed = await indexer.pass(previous: old.index, historyDays: 90, progress: { _ in })
        let chat = try #require(fixed.index.sessions.first)
        #expect(fixed.reused == 1 && fixed.reindexed == 0)
        #expect(chat.projectPath == "/work/app" && chat.effectiveProjectAssociation.location == .noProject)
        #expect(SessionProjectScope.noProject.conversationCount(in: fixed.index.sessions) == 1)
        #expect(fixed.index.managedProjectPaths == ["/work/app", "/expired"])
        #expect(F.assemble([chat], trusted: ["/work/app", "/expired"], managed: fixed.index.managedProjectPaths).isEmpty)
        try home.sql("""
            DELETE FROM settings WHERE scope='global';
            INSERT INTO settings VALUES
              ('global','thread-project-assignments','{"parent":{"projectKind":"local","projectId":"new"}}'),
              ('global','local-projects','{"new":{"id":"new","rootPaths":["/work/app"]}}');
            """, at: db)
        let restarted = home.indexer()
        let moved = await restarted.pass(previous: SessionIndex(), historyDays: 90, progress: { _ in })
        #expect(moved.reused == 1 && moved.index.sessions.first?.associatedProjectPath == "/work/app")
        #expect(moved.index.managedProjectPaths == ["/expired"])
        #expect(SessionProjectScope.noProject.conversationCount(in: moved.index.sessions) == 0)
        #expect(await home.indexer().loadCache()?.registeredCodexProjectPaths == ["/work/app"])
        try home.sql("DROP TABLE settings", at: db)
        let degraded = await restarted.pass(previous: moved.index, historyDays: 90, progress: { _ in })
        #expect(degraded.index.sessions.first?.associatedProjectPath == "/work/app")
        #expect(degraded.index.sessions.first?.projectAssociation?.isStale == true)
        #expect(degraded.index.managedProjectPaths == ["/expired"])
        #expect(degraded.index.registeredCodexProjectPaths == ["/work/app"])
    }
}

/// Opt-in qualification of the observed local schema. Reads metadata only, never rollout contents, and
/// reports aggregate counts rather than paths, conversation IDs or titles.
@Suite(.sandboxedWrites, .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_QUALIFY_PROJECT_METADATA"] == "1"))
struct ProjectOrganizationLocalAuditTests {
    @Test func localMetadataResolvesWithoutReadingConversations() {
        let home = AgentKind.codex.homeDirectory
        let (threads, depth) = CodexSessions.threads(cutoff: Date().addingTimeInterval(-90 * 86400), home: home)
        let metadata = CodexProjectAssociations.read(home: home, threads: threads, databaseFailed: depth.degraded != nil)
        #expect(metadata.globalState == .available && metadata.databaseState == .available)
        let managed = metadata.managedPaths.subtracting(metadata.registeredPaths)
        #expect(!managed.isEmpty, "This opt-in qualification needs a store with known folderless output mappings")
        let records = threads.map { thread in
            var record = OrganizationFixtures.record(thread.id, cwd: thread.cwd)
            record.source = thread.source
            return record
        }
        let resolved = metadata.applying(to: records, previous: [])
        let misattributed = resolved.compactMap(\.associatedProjectPath).filter(managed.contains).count
        #expect(misattributed == 0)
        let config = CodexConfig()
        let configured = Set(config.allProjects.map(ProjectAssembler.normalize))
        var index = SessionIndex()
        index.sessions = resolved
        index.managedProjectPaths = managed
        index.registeredCodexProjectPaths = metadata.registeredPaths
        let rows = ProjectAssembler.assemble(inventory: Inventory(), sessions: index, includeTemporary: true,
            claude: ClaudeConfig(home: home, userSettingsPath: "", userSettings: [:]), codex: config)
        let paths = Set(rows.map(\.path))
        let leaked = paths.intersection(managed).count
        let missingRegistered = configured.intersection(metadata.registeredPaths).subtracting(paths).count
        #expect(leaked == 0 && missingRegistered == 0)
        print("Project metadata qualification: \(records.count) recent threads, \(resolved.filter { $0.effectiveProjectAssociation.location == .noProject }.count) explicitly without a project, \(managed.count) managed workspaces, \(managed.intersection(configured).count) also configured, \(leaked) appear in Projects, \(configured.subtracting(managed).subtracting(paths).count) additional trust-only split workspaces omitted, \(missingRegistered) configured registered folders missing.")
    }
}

@MainActor @Suite(.sandboxedWrites)
struct ProjectOrganizationViewTests {
    private func model() throws -> AppModel {
        let model = FinderFixtures.model(finder: RecordingFinder())
        let records = [OrganizationFixtures.record("chat"), OrganizationFixtures.record("folder", cwd: OrganizationFixtures.workspace)]
        model.sessions.sessions = try OrganizationFixtures.folderless(["chat"]).applying(to: records, previous: [])
        model.sessions.indexedAt = Date(); model.lastRefresh = Date()
        model.rebuildCoverage()
        model.inventory.projects = OrganizationFixtures.assemble(model.sessions.sessions).map { var p = $0; p.exists = true; return p }
        return model
    }
    private func table(_ view: NSView) -> NSTableView? {
        if let table = view as? NSTableView, table.tableColumns.count > 5 { return table }
        return view.subviews.compactMap(table).first
    }
    private func settle(_ host: NSView, rows: Int? = nil) async throws {
        for _ in 0..<60 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
            if let rows, table(host)?.numberOfRows == rows { return }
        }
    }

    @Test func shortcutOpensOneConversationAndClearScopeRestoresAll() async throws {
        let model = try model()
        let (projects, projectHost) = RightClick.host(ProjectsView().environmentObject(model), size: NSSize(width: 807, height: 628))
        defer { projects.close() }
        try await settle(projectHost)
        #expect(AXTree.press("No project, 1 conversation", in: projectHost))
        #expect(model.sessionQuery.project == .noProject && model.sectionRequest == .sessions)
        let (sessions, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 807, height: 628))
        defer { sessions.close() }
        try await settle(host, rows: 1)
        #expect(table(host)?.numberOfRows == 1)
        #expect(AXTree.words(in: host).contains("Conversation scope"))
        #expect(AXTree.press("Clear scope", in: host))
        try await settle(host, rows: 2)
        #expect(table(host)?.numberOfRows == 2)
    }

    @Test func refreshedTitlesKeepSelectionAndReassignmentExplainsItsDeparture() async throws {
        let model = try model()
        model.openSessions(scope: .noProject)
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 807, height: 628))
        defer { window.close() }
        try await settle(host, rows: 1)
        let table = try #require(self.table(host))
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try await settle(host, rows: 1)
        model.sessions.sessions[0].title = "A clearer conversation name"
        model.sessions.indexedAt = Date()
        try await settle(host, rows: 1)
        #expect(table.selectedRow == 0)
        model.sessions.sessions[0].projectAssociation = ProjectAssociation(location: .folder(OrganizationFixtures.workspace), evidence: .membership)
        model.sessions.indexedAt = Date(); model.rebuildCoverage()
        try await settle(host, rows: 0)
        #expect(model.actionNotice?.contains("A clearer conversation name") == true)
        #expect(model.actionNotice?.contains("All conversations") == true)
    }

    @Test func scopesAndProjectsRenderInBothAppearancesAtMinimumSize() throws {
        for scheme in [ColorScheme.light, .dark] {
            let model = try model()
            try renderForReview(ProjectsView().environmentObject(model).preferredColorScheme(scheme),
                                size: NSSize(width: 807, height: 628), name: "organization-projects-\(scheme)")
            try renderForReview(SessionProjectChoices(options: SessionProjectOption.build(model.sessions.sessions),
                                selection: .noProject, noProjectCount: 1, unknownCount: 2, choose: { _ in }).preferredColorScheme(scheme),
                                size: NSSize(width: 360, height: 360), name: "organization-scopes-\(scheme)")
            model.openSessions(scope: .noProject)
            try renderForReview(SessionsView().environmentObject(model).preferredColorScheme(scheme),
                                size: NSSize(width: 807, height: 628), name: "organization-sessions-\(scheme)")
        }
    }
}
