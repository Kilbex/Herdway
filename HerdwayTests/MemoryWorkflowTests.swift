import AppKit
import Foundation
import MemoPierKit
import MemoPierWire
import SwiftUI
import Testing
@testable import Herdway

@Suite(.sandboxedWrites, .serialized)
struct MemoryWorkflowTests {
    @Test func scopeCacheRefreshesChangedFoldersAndPreservesFailures() throws {
        let (home, _, _) = try fixture()
        let file = home.appending(path: "projects.json")
        var cache = SessionScopeCache(), calls: [[String]] = [], refuse = false
        let time = Date()
        var starts = Dictionary(uniqueKeysWithValues: (0..<500).map { ("/p/\($0)", time) })
        func scan() -> [String: SessionMemoryScope] {
            cache.scopes(starts: starts, stamp: ScopeRegistryStamp(file), now: time) { paths in
                calls.append(paths)
                if refuse { throw CocoaError(.fileReadUnknown) }
                return Dictionary(uniqueKeysWithValues: paths.map { ($0, .init(path: $0, enabled: false, readable: false)) })
            }
        }
        #expect(scan().count == 500); #expect(calls.map(\.count) == [500])
        _ = scan(); #expect(calls.count == 1)
        starts["/new"] = time
        _ = scan(); #expect(calls.last == ["/new"])
        starts["/p/2"] = time.addingTimeInterval(1)
        _ = scan(); #expect(calls.last == ["/p/2"])
        let previous = scan()
        try Data("changed registry".utf8).write(to: file)
        refuse = true
        #expect(scan() == previous); #expect(calls.last?.count == 501)
        refuse = false
        _ = scan(); #expect(calls.last?.count == 501)
        cache.invalidate()
        _ = scan(); #expect(calls.map(\.count) == [500,1,1,501,501,501])
    }

    func fixture() throws -> (URL, URL, ProjectMemoryClient) {
        let base = TestSandbox.workNotesRoot.appending(path: "round15-" + UUID().uuidString).resolvingSymlinksInPath()
        let home = base.appending(path: "home"), repo = base.appending(path: "parent")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try gitRepository(repo)
        return (home, repo, ProjectMemoryClient(home: home, helper: "/fixture/memopier"))
    }
    func gitRepository(_ repo: URL) throws {
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        // Starting the developer tools on a busy runner can exceed the app's three-second deadline.
        let setupTimeout: Double = 15
        try #require(try Run.command("/usr/bin/git", ["init", "-q", repo.path], timeout: setupTimeout).status == 0)
        try #require(try Run.command("/usr/bin/git", ["-C", repo.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                                     "commit", "--allow-empty", "-qm", "fixture"], timeout: setupTimeout).status == 0)
    }
    func record(_ id: String, path: String, agent: AgentKind = .codex, surface: MemoryHostSurface = .codexTerminal, at: Date = Date()) -> SessionRecord {
        var record = MemoryActivityTests().session(id, agent: agent, at: at)
        record.projectPath = path; record.hostSurface = surface
        record.memoryDelivery = .init(toolsListed: true, startupText: true)
        return record
    }
    @Test func reachUsesRecordedCwdAndActualPrefixWorktreeAndDisabledBindings() async throws {
        let (home, parent, client) = try fixture()
        let child = parent.appending(path: "child"); try gitRepository(child)
        let enabled = try await client.setEnabled(path: child.path, enabled: true)
        let id = try #require(enabled.project?.id)
        try FileManager.default.createDirectory(at: child.appending(path: "Sources"), withIntermediateDirectories: true)
        let tree = parent.deletingLastPathComponent().appending(path: "linked")
        #expect(try Run.command("/usr/bin/git", ["-C", child.path, "worktree", "add", "--detach", tree.path]).status == 0)
        let nested = child.appending(path: "disabled"); try gitRepository(nested)
        let manager = ProjectManager(locations: Locations(home: home))
        _ = try manager.register(root: nested.path)
        var rows = [record("inside", path: child.path), record("subdir", path: child.appending(path: "Sources").path), record("worktree", path: tree.path),
                    record("nested", path: nested.path), record("umbrella", path: parent.path)]
        // Organization under an enabled project must not widen an unrelated cwd's access.
        rows[4].projectAssociation = ProjectAssociation(location: .folder(child.path), evidence: .membership)
        let reach = try await client.reach(records: rows, days: 14, labels: MemoryLabels())
        #expect(reach.total == 5); #expect(reach.reached == 3)
        #expect(reach.rows.filter { $0.project?.id == id }.reduce(0) { $0 + $1.sessions } == 3)
        #expect(reach.rows.first { $0.path == parent.path }?.state.contains("Contains") == true)
        let scopes = try await client.sessionScopes(records: rows)
        #expect(scopes[tree.path]?.projectID == id)
        #expect(scopes[tree.path]?.path == tree.path)
        #expect(scopes[tree.path]?.groupPath == child.path)
        #expect(reach.rows.first { $0.path == child.path }?.sessions == 3)
        #expect(MemorySessionGrouping.records(rows, path: child.path, scopes: scopes).count == 3)
        #expect(MemorySessionGrouping.records(rows, path: tree.path, scopes: scopes).count == 3)
        #expect(scopes[nested.path]?.enabled == false)
        #expect(scopes[parent.path]?.projectID == nil)
    }
    @Test func browsingUnregisteredReachCreatesNoRegistryAndMissingPathsAreDisabled() async throws {
        let (home, parent, client) = try fixture()
        let missing = parent.deletingLastPathComponent().appending(path: "gone").path
        let rows = (0..<3).map { record("missing-\($0)", path: missing) } + (0..<3).map { record("present-\($0)", path: parent.path) }
        let reach = try await client.reach(records: rows, days: 14, labels: MemoryLabels())
        #expect(reach.total == 6); #expect(reach.reached == 0)
        #expect(reach.rows.first { $0.path == missing }?.state == "Folder not available")
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Library/Application Support/MemoPierControl/projects.json").path))
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Library/Application Support/MemoPierControl/policy.lock").path))
    }
    @Test func setupHonorsEmptyChoicesAndReportsPartialFailure() async throws {
        let (home, parent, client) = try fixture()
        let result = await client.enableProject(path: parent.path, folders: [], following: false, includes: [])
        #expect(result.completed); #expect(result.steps.count == 1)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ".codex/config.toml").path))
        let child = parent.appending(path: "child"); try gitRepository(child)
        let childState = try await client.setEnabled(path: child.path, enabled: true)
        let childID = try #require(childState.project?.id)
        let folder = home.appending(path: "custom/memory")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("Index".utf8).write(to: folder.appending(path: "MEMORY.md"))
        try await client.configureIncludes(path: parent.path, selected: [childID])
        try await client.followClaude(path: parent.path, folders: [folder.path], enabled: true)
        let off = await client.enableProject(path: parent.path, folders: [], following: false, includes: [])
        #expect(off.completed)
        let state = try await client.snapshot(path: parent.path)
        #expect(state.project?.claudeFollow == nil); #expect(state.project?.includes?.isEmpty == true)
        let failure = await client.enableProject(path: child.path, folders: [home.appending(path: "invalid").path], following: true, includes: [])
        #expect(!failure.completed); #expect(failure.steps.first?.succeeded == true)
        #expect(failure.steps.last?.id == "import")
        #expect(try await client.snapshot(path: child.path).enabled)
    }
    @Test func customAndMissingFollowedFoldersRemainVisibleAndCanBeRemoved() async throws {
        let (_, parent, client) = try fixture()
        _ = try await client.setEnabled(path: parent.path, enabled: true)
        let folder = parent.deletingLastPathComponent().appending(path: "outside-vendor/memory")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("Index".utf8).write(to: folder.appending(path: "MEMORY.md"))
        try await client.followClaude(path: parent.path, folders: [folder.path], enabled: true)
        #expect(try await client.importFolders(path: parent.path).contains { $0.path == folder.path })
        try FileManager.default.removeItem(at: folder)
        let listed = try await client.importFolders(path: parent.path)
        #expect(listed.first { $0.path == folder.path }?.available == false)
        try await client.followClaude(path: parent.path, folders: [folder.path], enabled: true)
        try await client.followClaude(path: parent.path, folders: [], enabled: false)
        #expect(try await client.snapshot(path: parent.path).project?.claudeFollow == nil)
    }
    @Test func ordinaryCountsExcludeExecAndOwnerExclusions() {
        let now = Date()
        let ordinary = record("ordinary", path: "/fixture", at: now)
        let exec = record("exec", path: "/fixture", surface: .codexExec, at: now)
        var labels = MemoryLabels(); labels.excluded.insert(ordinary.id)
        #expect(MemoryReach.ordinary([ordinary, exec], labels: MemoryLabels(), since: now.addingTimeInterval(-1)).count == 1)
        #expect(MemoryReach.ordinary([ordinary, exec], labels: labels, since: now.addingTimeInterval(-1)).isEmpty)
    }
    @Test func sessionReferencesOpenIncludedMemoryAndKeepItsOwningProject() async throws {
        let (home, parent, client) = try fixture()
        _ = try await client.setEnabled(path: parent.path, enabled: true)
        let child = parent.appending(path: "child"); try gitRepository(child)
        let project = try #require(try await client.setEnabled(path: child.path, enabled: true).project)
        let agent = MemoryConnection(locations: Locations(home: home), path: child.path, actor: "claude-code", project: project.id, profile: .agent)
        let saved = agent.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string("Included Claude lesson"),
            "kind": .string("fact"), "details": .string("Complete child memory details"), "evidence": .string("Child fixture evidence")]))
        let ref = try #require(saved.result?["text"]?.string.flatMap { AgentSurface.references(in: $0).first })
        try await client.configureIncludes(path: parent.path, selected: [project.id])
        let item = try await client.memory(path: parent.path, reference: ref)
        #expect(item.summary == "Included Claude lesson")
        #expect(item.content == "Complete child memory details")
        let owningPath = try #require(item.projectPath)
        #expect(owningPath == child.path)
        #expect(try await client.evidence(path: owningPath, item: item).contains("Child fixture evidence"))
        try await client.save(path: owningPath, item: item, summary: "Edited child lesson", content: item.content)
        let childMemories = try await client.memories(path: child.path, query: "", source: "")
        #expect(childMemories.items.first?.summary == "Edited child lesson")
        #expect(try await client.memories(path: parent.path, query: "", source: "").items.isEmpty)
        _ = try await client.setEnabled(path: child.path, enabled: false)
        do {
            _ = try await client.memory(path: parent.path, reference: ref)
            Issue.record("A disabled included project must not be readable")
        } catch let error as ProjectMemoryFailure { #expect(error.code == "not_found") }
    }
    @Test func failedRecallsRemainInPilotOutcomeTotals() {
        var session = record("failed-recall", path: "/fixture")
        session.memoryCalls = [MemoryCall(id: "failed", tool: "recall", at: Date(), outcome: "error")]
        let summary = MemoryPilotReport.recalls([(session, session.memoryCalls![0])], labels: MemoryLabels())
        #expect(summary["total"] == .number(1))
        #expect(summary["unknown"] == .number(1))
    }
    @Test func pilotExportRetainsHealthyProjectsWhenAnotherFolderIsUnavailable() async throws {
        let (_, parent, client) = try fixture()
        let healthy = try #require(try await client.setEnabled(path: parent.path, enabled: true).project)
        let other = parent.appending(path: "other"); try gitRepository(other)
        let unavailable = try #require(try await client.setEnabled(path: other.path, enabled: true).project)
        try FileManager.default.moveItem(at: other, to: other.appendingPathExtension("moved"))
        let report = try await client.pilotReport(records: [record("healthy", path: parent.path), record("other", path: other.path)], days: 14)
        let projects = report["projects"]?.array ?? []
        #expect(projects.count == 2)
        #expect(projects.contains { $0["project_id"] == .string(healthy.id) && $0["ordinary_sessions"] == .number(1) })
        #expect(projects.contains { $0["project_id"] == .string(unavailable.id) && $0["engine"] == .null })
        #expect(projects.first { $0["project_id"] == .string(unavailable.id) }?["ordinary_sessions"] == .number(1))
        #expect(projects.first { $0["project_id"] == .string(unavailable.id) }?["disagreements"] == .null)
        #expect(MemoryPilotReport.markdown(report).contains("unavailable"))
    }
    @Test func pilotExportContainsCountsAndNoSourceText() async throws {
        let (home, parent, client) = try fixture()
        let project = try #require(try await client.setEnabled(path: parent.path, enabled: true).project)
        let connection = MemoryConnection(locations: Locations(home: home), path: parent.path, actor: "codex", project: project.id, profile: .agent)
        let saved = connection.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string("PRIVATE_MEMORY_MARKER"), "kind": .string("fact"), "evidence": .string("PRIVATE_EVIDENCE_MARKER")]))
        #expect(saved.ok)
        let now = Date(), query = "PRIVATE_QUERY_MARKER"
        #expect(connection.execute(MemoryRequest(operation: "recall", parameters: ["query": .string(query)])).ok)
        let transcript = parent.appending(path: "fixture.jsonl")
        let object: [String: Any] = ["type": "event_msg", "timestamp": ISO8601DateFormatter().string(from: now), "payload": ["type": "item_completed", "item": [
            "id": "call", "type": "McpToolCall", "server": "memopier", "tool": "recall", "arguments": ["query": query], "result": ["content": [["type": "text", "text": "No project memory matches \"q\".\nIf you establish the answer, remember it for the next agent."]]]]]]
        try JSONSerialization.data(withJSONObject: object).write(to: transcript)
        var record = record("report", path: parent.path, at: now)
        record.firstPrompt = "PRIVATE_PROMPT_MARKER"; record.transcriptPath = transcript.path
        record.memoryCalls = [MemoryCall(id: "call", tool: "recall", at: now, outcome: "unknown")]
        _ = try await MemoryLabelsStore.shared.label(session: record, call: record.memoryCalls![0], value: "helped", note: "PRIVATE_LABEL_NOTE")
        try await MemoryLabelsStore.shared.review(project: project.id, seconds: 42, decisions: 1)
        let report = try await client.pilotReport(records: [record], days: 14)
        #expect(report["projects"]?.array?.first?["ordinary_recalls"] == .number(1))
        #expect(report["projects"]?.array?.first?["by_ranker"]?["lex2"]?["total"] == .number(1))
        #expect(report["projects"]?.array?.first?["labels"]?["helped"] == .number(1))
        #expect(report["projects"]?.array?.first?["by_surface"]?.array?.first?["by_ranker"]?["lex2"]?["labels"]?["helped"] == .number(1))
        #expect(report["projects"]?.array?.first?["engine"]?["save_activity"]?["by_actor"]?["codex"] == .number(1))
        let output = parent.appending(path: "pilot.json")
        try await client.exportPilotReport(records: [record], days: 14, destination: output)
        let combined = try String(contentsOf: output, encoding: .utf8) + String(contentsOf: output.deletingPathExtension().appendingPathExtension("md"), encoding: .utf8)
        for marker in [query, "PRIVATE_MEMORY_MARKER", "PRIVATE_EVIDENCE_MARKER", "PRIVATE_PROMPT_MARKER", "PRIVATE_LABEL_NOTE"] { #expect(!combined.contains(marker)) }
        #expect(combined.contains("eligible_sessions") && !combined.contains("owner_labels"))
    }
    @Test func followRunnerRateLimitAndSerialization() async throws {
        let (home, parent, client) = try fixture()
        let p = try #require(try await client.setEnabled(path: parent.path, enabled: true).project)
        let child = parent.appending(path: "child"); try gitRepository(child)
        let q = try #require(try await client.setEnabled(path: child.path, enabled: true).project)
        var projects = [p, q]
        let folder = home.appending(path: "notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for i in projects.indices { projects[i].claudeFollow = ClaudeFollowState(folders: [folder.path]) }
        let fake = FollowProbe(projects: projects), runner = ClaudeFollowRunner()
        async let one: Void = runner.run(client: fake, trigger: .rescan)
        async let two: Void = runner.run(client: fake, trigger: .rescan)
        _ = await (one, two)
        #expect(await fake.maximum == 1)
        #expect(await fake.calls == 2)
        #expect(!ClaudeFollowRunner.isDue(now: Date(timeIntervalSince1970: 150), lastAttempt: Date(timeIntervalSince1970: 100), lastSync: nil, newest: nil, trigger: .rescan))
        #expect(ClaudeFollowRunner.isDue(now: Date(timeIntervalSince1970: 161), lastAttempt: Date(timeIntervalSince1970: 100), lastSync: nil, newest: nil, trigger: .rescan))
    }
    @Test func reportOnlyLaunchAndMarkdownDestinationAreSafe() async throws {
        #expect(Snapshotter.hasOutputRequest(screenshot: false, ready: false, memoryReport: true))
        #expect(!Snapshotter.hasOutputRequest(screenshot: false, ready: false, memoryReport: false))
        let (_, parent, client) = try fixture()
        let destination = parent.appending(path: "report.md")
        try await client.exportPilotReport(records: [], days: 14, destination: destination)
        let json = parent.appending(path: "report.json")
        let object = try JSONDecoder().decode(MemoryJSON.self, from: Data(contentsOf: json))
        #expect(object["format"] == .number(1))
        #expect(try String(contentsOf: destination, encoding: .utf8).hasPrefix("# Project Memory pilot report"))
    }
    @Test func contextCostsAndReviewPreviewFollowLinkedWorktreeBranch() async throws {
        let (home, parent, client) = try fixture()
        let p = try #require(try await client.setEnabled(path: parent.path, enabled: true).project)
        let tree = parent.deletingLastPathComponent().appending(path: "context-linked")
        #expect(try Run.command("/usr/bin/git", ["-C", parent.path, "worktree", "add", "-b", "context-other", tree.path]).status == 0)
        let owner = MemoryConnection(locations: Locations(home: home), path: tree.path, actor: "user", project: p.id, profile: .agent)
        #expect(owner.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string("Other branch startup context"), "kind": .string("constraint"), "scope": .string("branch"), "evidence": .string("Fixture verified")])).ok)
        let preview = try await client.startupPreview(path: tree.path, choices: [:])
        #expect(preview["lines_used"] == .number(1))
        let costs = try await client.contextCosts(paths: [tree.path])
        #expect((costs[tree.path]?.tokens ?? 0) > 0)
        #expect((costs[tree.path]?.units ?? 0) > (costs[parent.path]?.units ?? 0))
        let known = try await client.sessionScopes(records: [record("root-only", path: parent.path)])
        let inventoryCosts = try await client.contextCosts(paths: [tree.path], knownScopes: known.filter { $0.key == parent.path })
        #expect(inventoryCosts[tree.path]?.units == costs[tree.path]?.units)
    }
    @Test func configuredForecastIncludesPickupDefinitionAndItsAvailableStartupLine() async throws {
        let (_, parent, client) = try fixture()
        let project = try #require(try await client.setEnabled(path: parent.path, enabled: true).project)
        let off = try #require(try await client.contextCosts(paths: [parent.path])[parent.path])
        #expect(off.configuredTools?.count == 3)
        #expect(off.configuredTools?.contains { $0.name == "pickup" } == false)
        try await client.setWorkNotes(path: parent.path, enabled: true)
        let now = Date().timeIntervalSince1970
        let note = MemoryJSON.object(["session": .object(["agent": .string("claude-code"), "id": .string("forecast-fixture")]),
            "started": .number(now - 120), "last_record": .number(now - 60), "observed": .number(now), "folder": .string(parent.path), "filed_as": .string("started_here"), "state": .string("ended"), "last_reply": .object(["text": .string("PRIVATE_FORECAST_QUOTE")])])
        _ = try await client.putWorkNote(project: project.id, note: note)
        let on = try #require(try await client.contextCosts(paths: [parent.path])[parent.path])
        let before = try #require(off.sizingResult(serverID: "fixture")), after = try #require(on.sizingResult(serverID: "fixture"))
        #expect(after.toolCount == 4); #expect(after.tools.last?.name == "pickup")
        #expect(after.schemaTokensEstimate > before.schemaTokensEstimate)
        #expect(on.units > off.units); #expect(on.tokens > off.tokens)
        #expect(!String(describing: on).contains("PRIVATE_FORECAST_QUOTE"))
        try await client.setWorkNotes(path: parent.path, enabled: false)
        #expect(try await client.contextCosts(paths: [parent.path])[parent.path]?.configuredTools?.count == 3)
    }
    @Test func nativeSizingOnlyOverridesAnExactSupportedLauncherAndNeverAFailedBench() {
        let helper = "/fixture/memopier"
        var cost = ProjectMemoryContextCost(tokens: 1, bytes: 1, units: 1, configuredTools: [], helperPath: helper, configuredAgents: [.codex])
        let exact = MCPServerRecord(agent: .codex, scope: .user, projectPath: nil, pluginId: nil, name: "memopier", transport: .stdio,
            command: helper, args: ["memory", "mcp", "--project", "auto", "--actor", "codex", "--profile", "agent"], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [],
            enabled: true, enabledReason: nil, sourceFile: "/fixture/config.toml", startupTimeoutSec: nil, toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: helper, commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
        #expect(cost.sizingResult(server: exact, existing: nil) != nil)
        for args in [exact.args + ["--read-only"], exact.args + ["--no-digest"], ["memory", "mcp", "--project", "project_fixture", "--actor", "codex", "--profile", "agent"], ["memory", "mcp", "--project", "auto", "--actor", "codex", "--profile", "full"]] {
            var other = exact; other.args = args
            #expect(cost.sizingResult(server: other, existing: nil) == nil)
        }
        var other = exact; other.command = "/different/memopier"
        #expect(!cost.supports(other))
        other = exact; other.envKeys = ["MEMOPIER_HOME"]
        #expect(!cost.supports(other))
        other = exact; other.transport = .http; other.url = "https://example.invalid/memopier"
        #expect(!cost.supports(other))
        var failed = cost.sizingResult(serverID: exact.id)!
        failed.ok = false; failed.error = "Fixture handshake failed"
        #expect(cost.sizingResult(server: exact, existing: failed) == nil)
        cost.configuredAgents = []
        #expect(!cost.supports(exact))
    }

    @Test func followedFolderWatcherIgnoresStoreAndNestedWrites() throws {
        let (_, parent, _) = try fixture()
        let folder = parent.appending(path: "memory")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let watcher = DirectoryWatcher(paths: [folder.path], contentDirectories: [folder.path], onChange: {})
        #expect(watcher.isRelevant([folder.appending(path: "topic.md").path]))
        #expect(!watcher.isRelevant([folder.appending(path: "store.sqlite-wal").path]))
        #expect(!watcher.isRelevant([folder.appending(path: "nested/topic.md").path]))
        #expect(watcher.isRelevant([folder.path]))
    }

    @Test func pilotReportPerSurfaceSwitchesWithinDayAttributesCrossAgentArrivals() async throws {
        let (_, parent, client) = try fixture()
        _ = try await client.setEnabled(path: parent.path, enabled: true)
        let now = Date()
        let first = record("claude-1", path: parent.path, agent: .claude, surface: .claudeTerminal, at: now.addingTimeInterval(-3_600))
        let second = record("codex-1", path: parent.path, agent: .codex, surface: .codexTerminal, at: now.addingTimeInterval(-60))
        let report = try await client.pilotReport(records: [first, second], days: 14, now: now)
        let project = try #require(report["projects"]?.array?.first)
        #expect(project["switches_within_day"] == .number(1))
        let bySurface = project["by_surface"]?.array ?? []
        let codexRow = try #require(bySurface.first { $0["surface"] == .string("codexTerminal") })
        let claudeRow = try #require(bySurface.first { $0["surface"] == .string("claudeTerminal") })
        #expect(codexRow["switches_within_day"] == .number(1))
        #expect(claudeRow["switches_within_day"] == .number(0))
    }

    @Test func memoryReachAlignsWithPickupsOrdinaryAndCountsAntigravitySessions() async throws {
        let (_, parent, client) = try fixture()
        _ = try await client.setEnabled(path: parent.path, enabled: true)
        let now = Date()
        var child = record("child", path: parent.path, agent: .codex, surface: .codexTerminal, at: now)
        child.parentSessionId = "parent-1"
        let emptyPath = record("empty", path: "", agent: .codex, surface: .codexTerminal, at: now)
        var unassociatedAG = record("ag-unassoc", path: parent.path, agent: .antigravity, surface: .antigravityCLI, at: now)
        unassociatedAG.projectAssociation = ProjectAssociation(location: .unknown, evidence: .unavailable)
        var associatedAG = record("ag-assoc", path: parent.path, agent: .antigravity, surface: .antigravityCLI, at: now)
        associatedAG.projectAssociation = ProjectAssociation(location: .folder(parent.path), evidence: .workingDirectory)
        let ordinary = MemoryReach.ordinary([child, emptyPath, unassociatedAG, associatedAG],
                                            labels: MemoryLabels(), since: now.addingTimeInterval(-60))
        #expect(ordinary.map(\.sessionId) == ["ag-assoc"])
        let reach = try await client.reach(records: [child, emptyPath, unassociatedAG, associatedAG],
                                           days: 14, labels: MemoryLabels(), now: now)
        #expect(reach.total == 1)
        let row = try #require(reach.rows.first { $0.path == parent.path })
        #expect(row.sessions == 1 && row.codex == 0 && row.claude == 0 && row.antigravity == 1)
    }

    @Test func followRunnerSyncsOnNoteDeleteOlderMoveInAndCooldownFolderDelete() async throws {
        let (home, parent, client) = try fixture()
        var project = try #require(try await client.setEnabled(path: parent.path, enabled: true).project)
        let folder = home.appending(path: "follow-notes")
        let staging = home.appending(path: "follow-staging")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        let lastSync = Date().timeIntervalSince1970 - 30
        let oldDate = Date(timeIntervalSince1970: lastSync - 120)
        let keepNote = folder.appending(path: "keep.md")
        let doomedNote = folder.appending(path: "doomed.md")
        let incomingNote = staging.appending(path: "incoming.md")
        try Data("Keep".utf8).write(to: keepNote)
        try Data("Delete me".utf8).write(to: doomedNote)
        try Data("Older note moved in".utf8).write(to: incomingNote)
        for url in [keepNote, doomedNote, incomingNote, folder] {
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }

        project.claudeFollow = ClaudeFollowState(folders: [folder.path], lastSync: lastSync)
        let fake = FastFollowProbe(projects: [project])
        let runner = ClaudeFollowRunner()
        let baseNow = Date(timeIntervalSince1970: lastSync + 10)

        // Nothing newer than lastSync -> skipped.
        await runner.run(client: fake, trigger: .noteChange, now: baseNow)
        #expect(await fake.calls == 0)

        // Deleting one note while an older note remains advances folder mtime and triggers sync.
        try FileManager.default.removeItem(at: doomedNote)
        await runner.run(client: fake, trigger: .noteChange, now: baseNow.addingTimeInterval(10))
        #expect(await fake.calls == 1)

        // Moving in a note whose own mtime predates lastSync still advances folder mtime and triggers sync.
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: folder.path)
        try FileManager.default.moveItem(at: incomingNote, to: folder.appending(path: "incoming.md"))
        await runner.run(client: fake, trigger: .noteChange, now: baseNow.addingTimeInterval(130))
        #expect(await fake.calls == 2)

        // Deleting the followed folder during the 60s cooldown (`newest == nil`) still defers a retry.
        let cooldownRunner = ClaudeFollowRunner()
        let cooldownProbe = FastFollowProbe(projects: [project])
        let priorAttempt = Date().addingTimeInterval(-59.6)
        await cooldownRunner.run(client: cooldownProbe, trigger: .rescan, now: priorAttempt)
        #expect(await cooldownProbe.calls == 1)
        try FileManager.default.removeItem(at: folder)
        await cooldownRunner.run(client: cooldownProbe, trigger: .noteChange, now: Date())
        #expect(await cooldownProbe.calls == 1)
        for _ in 0..<40 {
            if await cooldownProbe.calls >= 2 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await cooldownProbe.calls == 2)
    }

    @Test func contextCostsInvalidatesCacheWhenGitBranchChanges() async throws {
        let (home, parent, client) = try fixture()
        let project = try #require(try await client.setEnabled(path: parent.path, enabled: true).project)
        #expect(try Run.command("/usr/bin/git", ["-C", parent.path, "checkout", "-b", "branch-scoped"]).status == 0)
        let owner = MemoryConnection(locations: Locations(home: home), path: parent.path, actor: "user", project: project.id, profile: .agent)
        #expect(owner.execute(MemoryRequest(operation: "remember", parameters: [
            "summary": .string("Branch-only startup constraint"),
            "kind": .string("constraint"),
            "scope": .string("branch"),
            "evidence": .string("Fixture verified"),
        ])).ok)

        let onBranch = try #require(try await client.contextCosts(paths: [parent.path])[parent.path])
        #expect(onBranch.units > 0 && onBranch.tokens > 0)

        // Switch branch in place without modifying memopier.sqlite or projects.json.
        #expect(try Run.command("/usr/bin/git", ["-C", parent.path, "checkout", "-"]).status == 0)
        let onDefault = try #require(try await client.contextCosts(paths: [parent.path])[parent.path])
        #expect(onDefault.units < onBranch.units && onDefault.tokens < onBranch.tokens)

        // Switching back restores the branch-scoped forecast immediately.
        #expect(try Run.command("/usr/bin/git", ["-C", parent.path, "checkout", "branch-scoped"]).status == 0)
        let backOnBranch = try #require(try await client.contextCosts(paths: [parent.path])[parent.path])
        #expect(backOnBranch.units == onBranch.units && backOnBranch.tokens == onBranch.tokens)

        // Linked worktrees use a `.git` file pointing to `gitdir:`; branch changes there invalidate too.
        let tree = parent.deletingLastPathComponent().appending(path: "branch-worktree")
        #expect(try Run.command("/usr/bin/git", ["-C", parent.path, "worktree", "add", "-b", "wt-scoped", tree.path]).status == 0)
        let wtOwner = MemoryConnection(locations: Locations(home: home), path: tree.path, actor: "user", project: project.id, profile: .agent)
        #expect(wtOwner.execute(MemoryRequest(operation: "remember", parameters: [
            "summary": .string("Worktree-branch startup constraint"),
            "kind": .string("constraint"),
            "scope": .string("branch"),
            "evidence": .string("Fixture verified"),
        ])).ok)
        let wtOnBranch = try #require(try await client.contextCosts(paths: [tree.path])[tree.path])
        #expect(wtOnBranch.units > 0)
        #expect(try Run.command("/usr/bin/git", ["-C", tree.path, "checkout", "--detach"]).status == 0)
        let wtDetached = try #require(try await client.contextCosts(paths: [tree.path])[tree.path])
        #expect(wtDetached.units < wtOnBranch.units)
    }

}

private actor FastFollowProbe: ClaudeFollowClient {
    let projects: [ManagedProject]
    var calls = 0
    init(projects: [ManagedProject]) { self.projects = projects }
    func followingProjects() -> [ManagedProject] { projects }
    func syncClaude(project: String) async -> MemoryJSON {
        calls += 1
        return .object(["counts": .object(["new": .number(1)])])
    }
}

private actor FollowProbe: ClaudeFollowClient {
    let projects: [ManagedProject]
    var active = 0, maximum = 0, calls = 0
    init(projects: [ManagedProject]) { self.projects = projects }
    func followingProjects() -> [ManagedProject] { projects }
    func syncClaude(project: String) async -> MemoryJSON {
        active += 1; maximum = max(maximum, active); calls += 1
        try? await Task.sleep(for: .milliseconds(25))
        active -= 1
        return .object(["counts": .object(["new": .number(1)])])
    }
}
