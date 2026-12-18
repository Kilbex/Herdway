import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct RuntimeMeasureBugReviewTests {
    @Test func aWatcherKeepsRequestedFilesAndHomesThatDoNotExistYet() throws {
        let root = TestSandbox.tempDirectory("watch-future-config")
        let agentHome = root.appending(path: ".codex")
        let state = root.appending(path: ".claude.json")
        let nestedHome = root.appending(path: ".gemini/antigravity")
        let watcher = DirectoryWatcher(paths: [agentHome.path, state.path, nestedHome.path]) {}

        #expect(DirectoryWatcher.nearestExistingDirectory(to: agentHome)?.path == root.path)
        #expect(DirectoryWatcher.nearestExistingDirectory(to: nestedHome)?.path == root.path)
        #expect(watcher.isRelevant([state.path]))
        #expect(watcher.isRelevant([agentHome.path]))
        #expect(watcher.isRelevant([agentHome.appending(path: "config.toml").path]))
        #expect(watcher.isRelevant([nestedHome.appending(path: "mcp_config.json").path]))
        #expect(!watcher.isRelevant([root.appending(path: "unrelated/settings.json").path]))
        #expect(!watcher.isRelevant([agentHome.appending(path: "sessions/2026/10/22/rollout.jsonl").path]))

        // The watch is not reinstalled when a first login or an agent installer creates these paths.
        try FileManager.default.createDirectory(at: agentHome, withIntermediateDirectories: true)
        try "{}".write(to: state, atomically: true, encoding: .utf8)
        #expect(watcher.isRelevant([state.path]))
        #expect(watcher.isRelevant([agentHome.appending(path: "config.toml").path]))
    }

    @Test func replacingOrRemovingAWatchedHomeIsRelevant() throws {
        let root = TestSandbox.tempDirectory("watch-root-change")
        let agentHome = root.appending(path: ".claude")
        try FileManager.default.createDirectory(at: agentHome, withIntermediateDirectories: true)
        let watcher = DirectoryWatcher(paths: [agentHome.path]) {}
        #expect(watcher.isRelevant([agentHome.path]))
        #expect(!watcher.isRelevant([root.path]))
    }

    private func claudeWindows(account: String?, modern: Bool, at: Date, used: Double) -> [QuotaWindow] {
        let reset = ISO8601DateFormatter().string(from: at.addingTimeInterval(3_600))
        let utilization: [String: Any] = modern
            ? ["limits": [["kind": "session", "group": "session", "percent": used, "resets_at": reset]]]
            : ["five_hour": ["utilization": used, "resets_at": reset],
               "seven_day_opus": ["utilization": used, "resets_at": reset]]
        var snapshot: [String: Any] = ["fetchedAtMs": at.timeIntervalSince1970 * 1_000, "utilization": utilization]
        if let account { snapshot["accountUuid"] = account }
        return QuotaReader.parseClaude(snapshot, source: "fixture")
    }

    @Test func claudeQuotaIdentitiesSeparateAccountsWithoutStoringTheirIdentifiers() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        for modern in [false, true] {
            let a = claudeWindows(account: "fixture-account-alpha", modern: modern, at: now, used: 90)
            let aAgain = claudeWindows(account: "fixture-account-alpha", modern: modern, at: now, used: 91)
            let b = claudeWindows(account: "fixture-account-beta", modern: modern, at: now, used: 90)
            #expect(!a.isEmpty)
            #expect(a.map(\.id) == aAgain.map(\.id))
            #expect(Set(a.map(\.id)).isDisjoint(with: b.map(\.id)))
            #expect(a.allSatisfy { !$0.id.contains("fixture-account-alpha") })
        }
        #expect(claudeWindows(account: nil, modern: false, at: now, used: 90).first?.id == "claude|five_hour")
        #expect(claudeWindows(account: nil, modern: true, at: now, used: 90).first?.id == "claude|session")
    }

    @Test func aFreshClaudeAccountGetsItsOwnQuotaNoticeEvenWithTheSameResetTime() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let a = claudeWindows(account: "alpha", modern: true, at: now, used: 90)
        let b = claudeWindows(account: "beta", modern: true, at: now, used: 90)
        var first = QuotaSnapshot()
        first.windows = a
        let said = QuotaNotifier.decide(first, ledger: QuotaNoticeLedger(), at: now)
        #expect(said.deliver.count == 1)
        var second = QuotaSnapshot()
        second.windows = b
        let switched = QuotaNotifier.decide(second, ledger: said.ledger, at: now)
        #expect(switched.deliver.count == 1)
        #expect(switched.cancel == said.schedule.map(\.id))
        #expect(switched.ledger.scheduled.keys.sorted() == switched.schedule.map(\.id).sorted())
        #expect(QuotaNotifier.decide(first, ledger: said.ledger, at: now).deliver.isEmpty)
    }

    @Test func claudeQuotaHistoryDoesNotDifferenceTwoAccountsPercentages() async throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let a = try #require(claudeWindows(account: "alpha", modern: true, at: now, used: 10).first)
        let b = try #require(claudeWindows(account: "beta", modern: true, at: now, used: 90).first)
        let store = QuotaHistory(file: TestSandbox.tempDirectory("quota-account-history").appending(path: "history.json"))
        let samples = [try #require(QuotaSample(a)), try #require(QuotaSample(b))]
        let history = await store.record(samples)
        #expect(history.series.count == 2)
        #expect(history.samples(for: a.id).map(\.usedPercent) == [10])
        #expect(history.samples(for: b.id).map(\.usedPercent) == [90])
    }

    private func server(_ lists: String = "") throws -> MCPServerRecord {
        let project = TestSandbox.tempDirectory("empty-codex-tool-list").path
        let doc = TOMLParser.parse("""
            [mcp_servers.fixture]
            url = "https://fixture.invalid/mcp"
            \(lists)
            """)
        return try #require(MCPScanner.codexProjectServers(doc: doc, project: project,
                                                          sourceFile: project + "/.codex/config.toml", trusted: true).first)
    }

    private func bench(_ s: MCPServerRecord) -> MCPBenchResult {
        MCPBenchResult(serverId: s.id, date: Date(), ok: true, error: nil, initializeMs: 50, toolsListMs: 5,
                       totalMs: 55, toolCount: 3, resourceCount: 0, promptCount: 0, schemaBytes: 36_000,
                       schemaTokensEstimate: 9_000, serverName: "fixture", serverVersion: "1", protocolVersion: "2025-06-18",
                       tools: ["a", "b", "c"].map { MCPToolInfo(name: $0, description: "", schemaTokensEstimate: 3_000, schemaBytes: 12_000) },
                       stderrTail: "", resolvedCommand: nil)
    }

    private func forecast(_ s: MCPServerRecord, measured: Bool) -> [ContextItem] {
        var inventory = Inventory()
        inventory.mcpServers = [s]
        var cache = ContextForecaster.FileTokenCache()
        let home = TestSandbox.tempDirectory("empty-codex-tool-list-configs")
        return ContextForecaster.projectItems(agent: s.agent, project: s.projectPath!, inv: inventory,
                                               bench: measured ? [s.id: bench(s)] : [:],
                                               claude: ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path, userSettings: [:]),
                                               codex: CodexConfig(home: home, configPath: home.appending(path: "config.toml").path, text: ""),
                                               claudeWindow: 200_000, cache: &cache).items.filter { $0.category == .mcpTools }
    }

    /// Codex's ToolFilter accepts an explicitly empty allow list and exposes none of the server's tools.
    /// The scanner previously made it indistinguishable from an absent key, charging all 9,000 tokens.
    @Test func anExplicitlyEmptyCodexAllowListExposesNoSchemas() throws {
        let s = try server("enabled_tools = []")
        let exposed = ContextForecaster.exposedTools(bench(s), server: s)
        #expect(exposed.count == 0)
        #expect(exposed.tokens == 0)
        let items = forecast(s, measured: true)
        #expect(items.reduce(0) { $0 + $1.tokens } == 0)
        #expect(items.allSatisfy { !$0.tokensUnknown })
    }

    /// This zero comes from configuration, so it is known even before a bench sizes the server's schemas.
    @Test func anEmptyCodexAllowListNeedsNoBenchToKnowItsContextCost() throws {
        let items = forecast(try server("enabled_tools = []"), measured: false)
        #expect(items.count == 1)
        #expect(items.first?.tokens == 0)
        #expect(items.first?.tokensUnknown == false)
    }

    @Test func anAbsentAllowListKeepsAllToolsAndADenyListStillFilters() throws {
        let absent = try server()
        #expect(ContextForecaster.exposedTools(bench(absent), server: absent).count == 3)
        #expect(forecast(absent, measured: true).first?.tokens == 9_000)
        let denied = try server("disabled_tools = [\"b\"]")
        #expect(ContextForecaster.exposedTools(bench(denied), server: denied).tokens == 6_000)
        let selected = try server("enabled_tools = [\"a\", \"b\"]\ndisabled_tools = [\"b\"]")
        #expect(ContextForecaster.exposedTools(bench(selected), server: selected).tokens == 3_000)
    }

    @Test func jsonScanningAlsoPreservesAnExplicitlyEmptyCodexAllowList() throws {
        let s = try #require(MCPScanner.fromJSONMap(["fixture": ["url": "https://fixture.invalid/mcp", "enabled_tools": [String]()]],
                                                   agent: .codex, scope: .user, projectPath: nil, pluginId: nil,
                                                   sourceFile: "/fixture/mcp.json").first)
        #expect(ContextForecaster.exposedTools(bench(s), server: s).count == 0)
        var claude = s
        claude.agent = .claude
        #expect(ContextForecaster.exposedTools(bench(claude), server: claude).count == 3)
    }

    @Test func theDoctorClearsItsSchemaFindingForAnEmptyCodexAllowList() async throws {
        let empty = try server("enabled_tools = []")
        var whole = try server()
        whole.name = "whole"
        var inventory = Inventory()
        inventory.mcpServers = [empty, whole]
        let findings = await DoctorEngine().diagnose(inventory: inventory, sessions: SessionIndex(), forecasts: [:],
                                                     bench: [empty.id: bench(empty), whole.id: bench(whole)], disk: DiskReport(), environment: [:])
        #expect(!findings.contains { $0.id == "mcp.bench.tokens.\(empty.id)" })
        #expect(findings.contains { $0.id == "mcp.bench.tokens.\(whole.id)" })
    }

    @Test func anOlderInventoryRecordStillDecodesAndKeepsItsPreviousMeaning() throws {
        let original = try server("enabled_tools = []")
        let encoded = try JSONEncoder().encode(original)
        let current = try JSONDecoder().decode(MCPServerRecord.self, from: encoded)
        #expect(ContextForecaster.exposedTools(bench(current), server: current).count == 0)
        var old = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        old.removeValue(forKey: "toolAllowListConfigured")
        let decoded = try JSONDecoder().decode(MCPServerRecord.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(ContextForecaster.exposedTools(bench(decoded), server: decoded).count == 3)
    }
}
