import Foundation
import SQLite3
import SwiftUI
import AppKit
import Testing
@testable import Herdway

@Suite(.sandboxedWrites, .serialized)
struct AntigravityRoadmapTests {
    @Test func declaredPathsKeepEdgeFiltersAndStopCycles() throws {
        let root = TestSandbox.tempDirectory("declared")
        for path in [".agents", "library/alpha", "library/beta", "library/experimental-one", "library/beta/nested"] {
            try FileManager.default.createDirectory(at: root.appending(path: path), withIntermediateDirectories: true)
        }
        let base = root.appending(path: ".agents/skills.json")
        try #"{"inherits":[{"path":".agents/common.json","include_only":["alpha","experimental-.*"]},{"path":"absent.json"}]}"#.write(to: base, atomically: true, encoding: .utf8)
        try #"{"inherits":[{"path":".agents/skills.json"}],"entries":[{"path":"library","exclude":["experimental-.*"]}]}"#
            .write(to: root.appending(path: ".agents/common.json"), atomically: true, encoding: .utf8)
        let result = AntigravityDeclarations.read(base, project: root.path)
        #expect(result.directories.map(\.lastPathComponent) == ["alpha"])
        #expect(result.issues.count == 2)
        #expect(result.issues.allSatisfy { $0.affectsSkills && !$0.affectsMCP })
        for name in ["plugin.json", ".antigravity-plugin/plugin.json", ".gemini-plugin/plugin.json"] {
            let dir = root.appending(path: UUID().uuidString), file = dir.appending(path: name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: file)
            #expect(AntigravityDeclarations.pluginManifest(dir)?.path == file.path)
        }
        let sidecar = root.appending(path: "sidecars/fixture/sidecar.json")
        try FileManager.default.createDirectory(at: sidecar.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: sidecar)
        #expect(AntigravityDeclarations.sidecars(root.appending(path: "sidecars")) == ["fixture"])
        let rules = root.appending(path: "GEMINI.md")
        try "See @[Guide](absent.md)".write(to: rules, atomically: true, encoding: .utf8)
        #expect(InstructionScanner.record(rules, kind: .geminiMd, loadedBy: [.antigravity], projectPath: root.path)?.missingImports == ["absent.md"])
        var browser = CapabilityBrowserState(agent: .antigravity)
        browser.surface = .agy
        #expect(browser.includesSurface(path: "/home/.gemini/config/shared"))
        #expect(browser.includesSurface(path: "/home/.gemini/antigravity-cli/skills"))
        #expect(!browser.includesSurface(path: "/home/.gemini/antigravity-ide/plugins"))
        #expect(!browser.includesSurface(path: "/home/.gemini/antigravity/skills"))
    }

    @Test func multiRootSummaryNeedsAnActualWorkingDirectory() throws {
        let file = TestSandbox.tempDirectory("multi-root").appending(path: "conversations/fixture.pb")
        var summary = AntigravitySummary(id: "fixture")
        summary.workspaces = ["/fixture/a", "/fixture/b"]
        summary.title = "Fixture"
        let source = AntigravityConversations.Source(file: file, product: "antigravity", summary: summary)
        let record = try #require(AntigravityConversations.summaryRecord(source, projects: [:], log: nil))
        #expect(record.projectPath.isEmpty && record.projectAssociation?.location == .unknown)
        let trajectory = AntigravityFixture.trajectory(workspace: "/fixture/b", created: Date(), parent: nil, project: nil, branch: nil)
        #expect(AntigravityConversations.location(source, trajectory: ProtoMessage(Data(trajectory.bytes)), projects: [:]).path == "/fixture/b")
    }

    @Test func writersRefuseRacesPreserveNeighborsAndUndoExactly() async throws {
        for (component, original) in [(AntigravitySwitch.mcp, "{ \"mcpServers\": { \"fixture\": {\"command\":\"/usr/bin/true\"}}, \"neighbor\":9.00 }\n"),
                                      (.plugin, "{ \"neighbor\":9.00 }\n"),
                                      (.hook, "{ \"fixture\": {\"SessionStart\":[{\"type\":\"command\",\"command\":\"/usr/bin/true\"}]}, \"neighbor\":9.00 }\n")] {
            let root = TestSandbox.tempDirectory("toggle")
            let file = root.appending(path: component.filename)
            try Data(original.utf8).write(to: file)
            if component == .plugin {
                let dir = root.appending(path: "plugins/fixture")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: dir.appending(path: "plugin.json"))
            }
            func inventory() -> Inventory {
                var result = Inventory()
                InventoryScanner().scanAntigravityUser(&result, antigravity: AntigravityConfig(home: root)) { _, _, _, _, _ in }
                return result
            }
            let fix = FixAction(label: "Disable fixture", kind: .antigravitySwitch(file: file.path, component: component, name: "fixture", enabled: false))
            let change = try #require(CapabilityChange.describe(fix, inventory: inventory(), context: .user))
            #expect(change.subjectIDs.count == 1)
            let plan = try FixPlanner.plan(fix, finding: nil)
            #expect(try Data(contentsOf: file) == Data(original.utf8))
            try Data((original + "\n").utf8).write(to: file)
            await #expect(throws: (any Error).self) { try await FixPlanner.commit(plan) }
            #expect(try Data(contentsOf: file) == Data((original + "\n").utf8))
            try Data(original.utf8).write(to: file)
            let recorder = WriteRecorder()
            try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
            #expect(try String(contentsOf: file, encoding: .utf8).contains("9.00"))
            let receipt = CapabilityChangeReceipt.verify(change, files: plan.files, inventory: inventory(), recordID: nil)
            #expect(receipt.result == .updated)
            let json = try #require(JSONC.object(at: file))
            let members = component.collection.flatMap { json[$0] as? [String: Any] } ?? json
            let def = try #require(members["fixture"] as? [String: Any])
            #expect(def.bool(component == .mcp ? "disabled" : "enabled") == (component == .mcp))
            if component == .mcp {
                let enable = try ClaudeSettingsEditor.planAntigravity(file: file.path, component: .mcp, name: "fixture", enabled: true)
                #expect(!enable.renderedText.contains("disabled"))
            }
            let record = FixRecord(id: UUID().uuidString, appliedAt: Date(), origin: .fix, fixID: "fixture", fixLabel: "Fixture",
                                   findingID: nil, findingTitle: nil, agent: .antigravity, writes: recorder.recorded, metrics: [], before: [], after: [])
            _ = try UndoExecutor.undo(record)
            #expect(try Data(contentsOf: file) == Data(original.utf8))
        }
    }

    /// Bug check 2026-12-05: agy's limit sentence says when it resets, and agy 1.5 names a spawn by its `TypeName`.
    /// All 16 Antigravity limits here read "usage limit" with no reset, and every sub-agent was "Subagent".
    @Test func aLimitKeepsItsResetAndASpawnItsTypeName() throws {
        let root = TestSandbox.tempDirectory("agy-limit").appending(path: "antigravity-cli")
        let created = Date(timeIntervalSince1970: 1_796_000_000)
        let spawn = AntigravityFixture.EditStep(tool: "invoke_subagent", arguments: ["Prompt": "Audit the app", "Role": "auditor", "TypeName": "research"],
                                                type: 132, madeAfter: 20)
        let file = try AntigravityFixture.conversation("limit-fixture", in: root, requests: [.init(input: 30, output: 5, cacheRead: 15)],
                                                       created: created, edits: [spawn])
        let limitAt = created.addingTimeInterval(60)
        var error = ProtoWriter()
        error.string(1, "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 4h34m12s.")
        try AntigravityFixture.exec(file, "INSERT INTO steps (idx, step_type, status, metadata, error_details) VALUES (3, 17, 3, X'\(AntigravityFixture.stepMetadata(created: limitAt, tool: nil).hex)', X'\(error.hex)');")
        let record = try #require(AntigravityConversations.parse(.init(file: file, product: "antigravity-cli"), projects: [:]).record)
        let limit = try #require(record.endings?.last)
        #expect(limit.kind == .limit)
        #expect(limit.window == .session)
        #expect(limit.resetsAt.map { abs($0.timeIntervalSince(limitAt.addingTimeInterval(4 * 3600 + 34 * 60 + 12))) < 1 } == true)
        #expect(record.agentsSpawned == ["research": 1])
        #expect(AntigravityDiagnostics.resetsIn("Quota pool exhausted. Resets in 163h20m5s.") == TimeInterval(163 * 3600 + 20 * 60 + 5))
        #expect(AntigravityDiagnostics.resetsIn("RESOURCE_EXHAUSTED (code 429)") == nil)
    }

    @Test func anIdleTurnReportsItsFinalPermissionRefusalUntilThePlannerContinues() throws {
        let root = TestSandbox.tempDirectory("agy-refusal").appending(path: "antigravity-cli")
        let step = AntigravityFixture.EditStep(tool: "call_mcp_tool", arguments: ["ServerName": "example", "ToolName": "read"],
                                              status: 7, type: 132)
        let file = try AntigravityFixture.conversation("denied", in: root, requests: [.init(input: 10)], edits: [step])
        var summary = AntigravitySummary(id: "denied")
        summary.status = "CASCADE_RUN_STATUS_IDLE"
        func ending() -> TurnEnding? {
            AntigravityConversations.parse(.init(file: file, product: "antigravity-cli", summary: summary), projects: [:]).record?.lastTurnEnding
        }
        #expect(ending() == nil)
        var error = ProtoWriter()
        error.string(1, #"permission check failed for mcp "example/read": user denied permission for mcp(example/read)"#)
        try AntigravityFixture.exec(file, "UPDATE steps SET error_details=X'\(error.hex)' WHERE idx=2")
        #expect(ending()?.kind == .error)
        #expect(ending()?.message == "user denied permission")
        let denied = try #require(AntigravityConversations.parse(.init(file: file, product: "antigravity-cli", summary: summary), projects: [:]).record)
        #expect(InterruptionWeek.build([denied]).counts[.error] == 1)
        summary.status = "CASCADE_RUN_STATUS_RUNNING"
        #expect(ending() == nil)
        summary.status = "CASCADE_RUN_STATUS_IDLE"
        try AntigravityFixture.exec(file, "INSERT INTO steps (idx, step_type, status) VALUES (3, 15, 3)")
        #expect(ending() == nil)
    }

    @Test func sqliteReadersUseCommittedWalWhileWriterIsOpen() throws {
        let root = TestSandbox.tempDirectory("wal").appending(path: "antigravity-cli")
        let file = try AntigravityFixture.conversation("wal-fixture", in: root, requests: [.init(input: 30, output: 5, cacheRead: 15)])
        var writer: OpaquePointer?
        #expect(sqlite3_open(file.path, &writer) == SQLITE_OK)
        defer { sqlite3_close(writer) }
        func run(_ sql: String) throws {
            guard sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }
        try run("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0")
        var reply = ProtoWriter()
        reply.message(20) { $0.string(1, "Visible fixture reply"); $0.string(3, "Private thinking") }
        try run("UPDATE steps SET step_payload=X'\(reply.hex)' WHERE step_type=15")
        try run("BEGIN IMMEDIATE; UPDATE gen_metadata SET data=NULL")
        let source = AntigravityConversations.Source(file: file, product: "antigravity-cli")
        // Time only the writer's lock acquisition and commit. Full history parsing also performs local path and tool resolution.
        for _ in 0..<8 {
            let result = AntigravityConversations.parse(source, projects: [:])
            let record = try #require(result.record)
            #expect(!result.readFailed && record.firstTurnContextTokens == 45)
            #expect(record.lastTurnEnding?.kind == .finished)
            #expect(AntigravityDiagnostics.lastWords(file.path, limit: 65536).reply?.text == "Visible fixture reply")
            #expect(AntigravityDiagnostics.timeline(file, record: record).points.first?.context == 45)
        }
        #expect(SQLite.journal.entry(for: file.path) == nil)
        let start = ContinuousClock.now
        try run("ROLLBACK; BEGIN IMMEDIATE; COMMIT")
        #expect(start.duration(to: .now) < .milliseconds(100))
    }

    @Test func liveReadsShareTheWALWithConcurrentCommits() async throws {
        let root = TestSandbox.tempDirectory("wal-writer").appending(path: "antigravity-cli")
        let file = try AntigravityFixture.conversation("frames", in: root, requests: [.init(input: 47, output: 2)])
        let path = file.path
        var setup: OpaquePointer?
        #expect(sqlite3_open(path, &setup) == SQLITE_OK)
        defer { sqlite3_close(setup) }
        #expect(sqlite3_exec(setup, "PRAGMA journal_mode=WAL; CREATE TABLE fixture (value INTEGER)", nil, nil, nil) == SQLITE_OK)
        let writer = Task.detached { () -> Bool in
            var connection: OpaquePointer?
            guard sqlite3_open(path, &connection) == SQLITE_OK else { return false }
            defer { sqlite3_close(connection) }
            guard sqlite3_exec(connection, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0", nil, nil, nil) == SQLITE_OK else { return false }
            for index in 0..<40 {
                guard sqlite3_exec(connection, "BEGIN IMMEDIATE; INSERT INTO fixture VALUES (\(index)); COMMIT", nil, nil, nil) == SQLITE_OK else { return false }
                try? await Task.sleep(for: .milliseconds(2))
            }
            return true
        }
        for _ in 0..<40 {
            guard case .success(let rows) = AntigravityRequest.read(path, patience: .standard) else {
                Issue.record("Could not read the committed generation during a concurrent write")
                break
            }
            #expect((rows.first?["request"] as? AntigravityRequest)?.context == 47)
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await writer.value)
        #expect(SQLite.journal.entry(for: path) == nil)
    }

    @Test func liveRuntimeRequiresEvidenceForTheSameHost() throws {
        let root = TestSandbox.tempDirectory("live-agy").appending(path: "antigravity-cli")
        _ = try AntigravityFixture.conversation("active", in: root, requests: [.init(input: 40, output: 10)])
        try AntigravityFixture.summaries(in: root, [.init(id: "active"), .init(id: "mirror")])
        let index = root.appending(path: "conversation_summaries.db")
        var writer: OpaquePointer?
        #expect(sqlite3_open(index.path, &writer) == SQLITE_OK)
        defer { sqlite3_close(writer) }
        #expect(sqlite3_exec(writer, "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_RUNNING'", nil, nil, nil) == SQLITE_OK)
        let process = LiveProcess(pid: getpid(), ppid: 1, cpuPercent: 0, rssBytes: 0, elapsedSeconds: 20, command: "agy", executable: "/test/agy", agent: .antigravity, role: .agent, children: [], depth: 0)
        var reader = AntigravityLiveReader()
        #expect(reader.sessions(roots: [root], processes: [], index: SessionIndex()).isEmpty)
        let live = reader.sessions(roots: [root], processes: [process], index: SessionIndex())
        #expect(live.count == 1 && live.first?.contextSeries == [40] && live.first?.state.isWorking == true)
        #expect(sqlite3_exec(writer, "PRAGMA journal_mode=DELETE; BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
        // An exclusive transaction can change the stamp before its new state becomes readable.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: index.path)
        #expect(reader.sessions(roots: [root], processes: [process], index: SessionIndex()).first?.state.isWorking == true)
        #expect(reader.sessions(roots: [root], processes: [process], index: SessionIndex()).isEmpty)
        #expect(sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        #expect(reader.sessions(roots: [root], processes: [process], index: SessionIndex()).first?.contextSeries == [40])
        #expect(sqlite3_exec(writer, "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE'", nil, nil, nil) == SQLITE_OK)
        #expect(reader.sessions(roots: [root], processes: [process], index: SessionIndex()).isEmpty)

        let physical = root.appending(path: "fixture-lock-directory")
        try FileManager.default.createDirectory(at: physical, withIntermediateDirectories: true)
        let presenceFolder = root.appending(path: "presence")
        try FileManager.default.createSymbolicLink(at: presenceFolder, withDestinationURL: physical)
        let presence = presenceFolder.appending(path: "active.lock")
        try Data().write(to: presence)
        let handle = try FileHandle(forReadingFrom: presence)
        let sessionIndex = SessionIndex()
        let ready = reader.sessions(roots: [root], processes: [process], index: sessionIndex).first
        #expect(ready?.pid == getpid() && ready?.turn?.phase == .ready)
        if ProcessInfo.processInfo.environment["HERDWAY_MEMORY_LOAD_PROBE"] == "1" {
            var samples: [Double] = []
            for _ in 0..<40 {
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                let sessions = reader.sessions(roots: [root], processes: [process], index: sessionIndex)
                samples.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000)
                #expect(sessions.first?.turn?.phase == .ready)
            }
            let p95 = samples.sorted()[37]
            // 30 ms every two seconds is 1.5% of one core.
            print("ANTIGRAVITY_IDLE_POLL samples=40 thread_cpu_p95_ms=\(p95) interval_s=2")
            #expect(p95 < 30)
        }
        try handle.close()
        #expect(reader.sessions(roots: [root], processes: [process], index: sessionIndex).isEmpty)
    }

    @Test func liveRuntimeRevealsTheAvailableConversationFile() throws {
        let root = TestSandbox.tempDirectory("live-conversation-file").appending(path: "antigravity-cli")
        let encrypted = try AntigravityFixture.encrypted("active", in: root)
        try AntigravityFixture.summaries(in: root, [.init(id: "active")])
        try AntigravityFixture.exec(root.appending(path: "conversation_summaries.db"),
                                    "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_RUNNING'")
        let process = LiveProcess(pid: getpid(), ppid: 1, cpuPercent: 0, rssBytes: 0, elapsedSeconds: 20,
                                  command: "agy", executable: "/test/agy", agent: .antigravity, role: .agent,
                                  children: [], depth: 0)
        var reader = AntigravityLiveReader()
        func current() throws -> LiveSession {
            try #require(reader.sessions(roots: [root], processes: [process], index: SessionIndex()).first)
        }
        #expect(try current().transcriptPath == encrypted.path)
        let database = try AntigravityFixture.conversation("active", in: root, requests: [.init(input: 40, output: 10)])
        let readable = try current()
        #expect(readable.transcriptPath == database.path && readable.contextTokens == 40)
        try FileManager.default.removeItem(at: database)
        let fallback = try current()
        #expect(fallback.transcriptPath == encrypted.path && fallback.contextTokens == nil)
    }

    private func session(_ id: String, agent: AgentKind, parent: String? = nil, checkout: String, phase: LiveTurn.Phase) -> LiveSession {
        var item = LiveSession(agent: agent, sessionId: id, name: "PRIVATE-" + id, cwd: checkout, status: "", isProcessAlive: true)
        item.parentSessionId = parent
        item.checkoutPath = checkout
        item.turn = LiveTurn(phase: phase, waitingFor: phase == .waiting ? "permission prompt" : nil)
        return item
    }

    @MainActor @Test func liveShortcutOptInSurvivesRelaunch() {
        let store = TestDefaults.make("roadmap-hotkey")
        let prefs = Preferences(defaults: store)
        #expect(!prefs.globalLiveShortcut)
        prefs.globalLiveShortcut = true
        let reopened = Preferences(defaults: store)
        #expect(reopened.globalLiveShortcut)
        reopened.globalLiveShortcut = false
        #expect(!Preferences(defaults: store).globalLiveShortcut)
    }

    @Test func familiesKeepWorktreesApartAndBubbleChildWaits() throws {
        let main = "/fixture/private-main", linked = "/fixture/private-linked"
        let parent = session("p", agent: .codex, checkout: main, phase: .ready)
        let child = session("c", agent: .codex, parent: "p", checkout: main, phase: .waiting)
        let grandchild = session("g", agent: .codex, parent: "c", checkout: main, phase: .working)
        let other = session("o", agent: .antigravity, checkout: main, phase: .working)
        let separate = session("s", agent: .claude, checkout: linked, phase: .working)
        let rows = [child, other, grandchild, separate, parent]
        let groups = LiveFamily.group(rows)
        #expect(groups.map(\.id) == LiveFamily.group(Array(rows.reversed())).map(\.id))
        #expect(groups.count == 3 && groups.first?.parent.id == parent.id)
        #expect(groups.first?.children.map(\.id) == [child.id, grandchild.id])
        #expect(groups.first?.overlap == 2)
        #expect(groups.first { $0.id == separate.id }?.overlap == 1)
        var orphan = child
        orphan.parentSessionId = "absent"
        #expect(LiveFamily.group([orphan]).first?.parent.id == orphan.id)
    }

    @MainActor @Test func menuOverflowCountsSessionsInsideHiddenFamilies() async throws {
        let model = AppModel()
        model.runtime.liveSessions = [
            session("a", agent: .codex, checkout: "/a", phase: .waiting),
            session("b", agent: .codex, checkout: "/b", phase: .waiting),
            session("c", agent: .codex, checkout: "/c", phase: .ready),
            session("child1", agent: .codex, parent: "c", checkout: "/c", phase: .waiting),
            session("child2", agent: .codex, parent: "c", checkout: "/c", phase: .waiting),
        ]
        let panel = MenuBarDashboard(now: Date(), openSection: { _ in }, openQuota: {}, rescan: {},
                                     showingCacheInfo: .constant(false)).environmentObject(model)
        let (window, host) = RightClick.host(panel, size: NSSize(width: 392, height: 600))
        defer { window.close() }
        let link = "View 3 more live sessions · 2 waiting for you"
        for _ in 0..<30 {
            host.layoutSubtreeIfNeeded()
            if AXTree.contains(link, in: host) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(AXTree.contains(link, in: host), "\(AXTree.words(in: host))")
    }

    @Test func statusFeedContainsOnlyAggregatesAndExpires() throws {
        let date = Date(timeIntervalSince1970: 10000)
        var runtime = RuntimeSnapshot()
        runtime.sampledAt = date
        runtime.liveSessions = [session("PRIVATE", agent: .antigravity, checkout: "/PRIVATE/path", phase: .working)]
        let window = QuotaWindow(agent: .codex, label: "PRIVATE-name", usedPercent: 60, resetsAt: date.addingTimeInterval(120),
                                 windowSeconds: 18000, fetchedAt: date, plan: "PRIVATE-plan", source: "/PRIVATE/source")
        let status = LocalStatus(quota: QuotaSnapshot(windows: [window], readAt: date), runtime: runtime, doctor: 3, notes: true, now: date)
        let data = try LocalStatus.encoded(status)
        #expect(!String(decoding: data, as: UTF8.self).contains("PRIVATE"))
        let file = TestSandbox.tempDirectory("status").appending(path: "status.json")
        #expect(LocalStatus.read(file, now: date).stale)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try data.write(to: file)
        let fresh = LocalStatus.read(file, now: date)
        #expect(!fresh.stale && fresh.live?.working == 1 && fresh.quota_windows.first?.percent_left == 40)
        let old = LocalStatus.read(file, now: date.addingTimeInterval(130))
        #expect(old.stale && old.quota_windows.first?.stale == true && old.quota_windows.first?.percent_left == nil)
        #expect(MCPStartupTimeout.defaultSeconds(for: .codex, version: "0.117.0") == 10)
        #expect(MCPStartupTimeout.defaultSeconds(for: .codex, version: "0.118.0") == 30)
        let injected = "odd;echo 'name'"
        let routes = NativeCapability.routes(.antigravity, operation: .mcp, name: injected, path: nil, enabled: true)
        #expect(routes.last?.text == "agy mcp disable " + Shell.quote(injected))
        #expect(NativeCapability.routes(.antigravity, operation: .mcp, name: "--help", path: nil, enabled: true).count == 1)
    }

    @MainActor @Test(arguments: [true, false])
    func privacyCountsUpdateWhenAnExistingSessionFinishes(compact: Bool) async throws {
        let model = AppModel()
        model.runtime.liveSessions = (0..<4).map {
            session(String($0), agent: .codex, checkout: "/fixture", phase: .working)
        }
        let (window, host) = RightClick.host(PrivacyDashboard(compact: compact).environmentObject(model),
                                             size: NSSize(width: compact ? 392 : 1040, height: 480))
        defer { window.close() }
        func showsCount(_ count: Int) async throws -> Bool {
            for _ in 0..<30 {
                host.layoutSubtreeIfNeeded()
                if AXTree.words(in: host).contains(where: { $0.contains(String(count)) }) { return true }
                try await Task.sleep(for: .milliseconds(20))
            }
            return false
        }
        try #require(await showsCount(4))
        model.runtime.liveSessions[0].turn?.phase = .ready
        #expect(try await showsCount(3))
        #expect(try await showsCount(1))
    }

    @MainActor @Test func privacyDashboardRendersInBothAppearances() throws {
        func fixture(_ name: String, cost: Double) -> AppModel {
            let model = designModel()
            model.privacyMode = true
            let path = "/Users/example/\(name)"
            model.inventory.projects = [FinderFixtures.project(path)]
            var row = FinderFixtures.session(name, project: path, transcript: path + "/session.jsonl")
            row.firstPrompt = "Review \(name)"
            row.costEstimate = cost
            model.sessions.sessions = [row]
            model.comparableTotals.cost = cost
            return model
        }

        func render(_ model: AppModel, compact: Bool, scheme: ColorScheme) throws -> Data {
            let size = CGSize(width: compact ? 392 : 1040, height: compact ? 340 : 680)
            let view = PrivacyDashboard(compact: compact).environmentObject(model).environment(\.colorScheme, scheme)
                .frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: view)
            let frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = host
            host.frame = frame
            window.displayIfNeeded()
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: frame))
            host.cacheDisplay(in: frame, to: rep)
            #expect(rep.pixelsWide >= Int(size.width) && rep.pixelsHigh >= Int(size.height))
            let labels = AXTree.words(in: host).joined(separator: " ")
            #expect(labels.contains("Privacy Mode") && labels.contains("Working") && labels.contains("Ready"))
            #expect(!labels.contains("$") && !labels.contains("/Users/"))
            for project in model.inventory.projects {
                #expect(!labels.contains(project.path) && !labels.contains(project.name))
            }
            return try #require(rep.representation(using: .png, properties: [:]))
        }

        // Different private values must produce the same image, even for text hidden from VoiceOver.
        // A visible quota change must produce a different image so a blank capture cannot pass.
        let original = fixture("AtlasPrivate", cost: 16_255)
        let changed = fixture("OrionConfidential", cost: 37)
        let withoutQuota = fixture("AtlasPrivate", cost: 16_255)
        withoutQuota.quota.windows = []
        let folder = ProcessInfo.processInfo.environment["HERDWAY_PROJECT_MEMORY_REVIEW_DIR"].map { URL(fileURLWithPath: $0) }
        for (name, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            for compact in [true, false] {
                let png = try render(original, compact: compact, scheme: scheme)
                let other = try render(changed, compact: compact, scheme: scheme)
                let empty = try render(withoutQuota, compact: compact, scheme: scheme)
                #expect(png == other, "Private values changed the rendered dashboard")
                #expect(png != empty, "The quota rows should be visible")
                if let folder {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try png.write(to: folder.appending(path: "privacy-\(compact ? "menu" : "main")-\(name).png"))
                }
            }
        }
    }
}
