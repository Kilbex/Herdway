import Testing
import Foundation
@testable import Herdway

/// Runs a newer quota poll while the first poll waits for notification permission.
private actor UpdatingQuotaNoticeDelivery: NoticeDelivery {
    private var onAuthorization: (@Sendable () async -> Void)?
    private var onResetPost: (@Sendable () async -> Void)?
    private(set) var posted: [QuotaNotice] = []
    private(set) var cancelled: [String] = []

    func updateDuringAuthorization(_ update: @escaping @Sendable () async -> Void) {
        onAuthorization = update
    }

    func updateDuringResetPost(_ update: @escaping @Sendable () async -> Void) {
        onResetPost = update
    }

    func authorization() async -> NoticeAuthorization { .allowed }

    func requestAuthorization() async -> Bool {
        let update = onAuthorization
        onAuthorization = nil
        await update?()
        return true
    }

    func post(_ notice: QuotaNotice) async -> Bool {
        posted.append(notice)
        if notice.kind == .reset {
            let update = onResetPost
            onResetPost = nil
            await update?()
        }
        return true
    }

    func cancel(_ ids: [String]) async { cancelled += ids }
}

@MainActor
@Suite(.sandboxedWrites)
struct AutomaticBenchQueueAuditTests {
    private func server(_ name: String, command: String = "/usr/bin/true") -> MCPServerRecord {
        MCPScanner.record(name: name, fields: MCPFields(json: ["command": command]), agent: .claude, scope: .user,
                          projectPath: nil, pluginId: nil, sourceFile: "/fixture/settings.json", enabled: true, enabledReason: nil)
    }

    private func result(_ server: MCPServerRecord) -> MCPBenchResult {
        MCPBenchResult(serverId: server.id, date: Date(), ok: false, error: "Fixture", initializeMs: 0,
                       toolsListMs: 0, totalMs: 0, toolCount: 0, resourceCount: 0, promptCount: 0,
                       schemaBytes: 0, schemaTokensEstimate: 0, tools: [], stderrTail: "",
                       configFingerprint: MCPBench.configFingerprint(server))
    }

    @Test(arguments: ["opt-out", "disabled", "removed", "changed-command", "refresh"])
    func automaticChecksRevalidateTheQueueAfterEachServer(_ change: String) async {
        let domain = TestSandbox.defaultsDomain("bench-queue")
        let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = Preferences(defaults: defaults)
        preferences.firstLaunchDone = true
        preferences.autoBenchStdio = true
        let model = AppModel(preferences: preferences)
        model.inventory.mcpServers = [server("first"), server("second")]
        var checked: [MCPServerRecord] = []
        model.benchRunner = { [weak model] current, _, _ in
            checked.append(current)
            if checked.count == 1, let model {
                switch change {
                case "opt-out": preferences.autoBenchStdio = false
                case "disabled":
                    for index in model.inventory.mcpServers.indices {
                        model.inventory.mcpServers[index].enabled = false
                    }
                case "removed": model.inventory.mcpServers = []
                case "changed-command":
                    model.inventory.mcpServers = model.inventory.mcpServers.map {
                        $0.id == current.id ? $0 : server($0.name, command: "/usr/bin/false")
                    }
                default: model.isRefreshing = true
                }
            }
            return result(current)
        }

        await model.autoBenchIfNeeded()

        if change == "changed-command" {
            #expect(checked.count == 2)
            #expect(checked.last?.command == "/usr/bin/false", "the old queued command must never start")
        } else {
            #expect(checked.count == 1, "the remaining automatic check was invalidated while the first ran")
        }
        #expect(!model.isBenching)
    }

    @Test(arguments: [false, true])
    func bulkChecksSkipUnapprovedProjectServers(inProject: Bool) async {
        let model = AppModel(preferences: Preferences(defaults: TestDefaults.make("bench-bulk-project")))
        let project = TestSandbox.tempDirectory("bench-bulk-project").path
        let personal = MCPScanner.record(name: "personal", fields: MCPFields(json: ["url": "https://personal.invalid/mcp"]),
            agent: .opencode, scope: .user, projectPath: nil, pluginId: nil, sourceFile: "/fixture/opencode.json",
            enabled: true, enabledReason: nil)
        var projectServers: [MCPServerRecord] = []
        for (agent, file) in [(AgentKind.opencode, "opencode.json"), (.cursor, ".cursor/mcp.json")] {
            projectServers += MCPScanner.fromJSONMap([
                "http": ["type": "http", "url": "https://project.invalid/mcp"],
                "sse": ["type": "sse", "url": "https://project.invalid/sse"],
                "stdio": ["command": "/usr/bin/true"]
            ], agent: agent, scope: .project, projectPath: project, pluginId: nil, sourceFile: project + "/" + file)
        }
        for index in projectServers.indices { projectServers[index].projectFolderTrusted = false }
        #expect(projectServers.filter(\.enabled).count == 6)
        model.inventory.mcpServers = projectServers + [personal]
        var checked: [String] = []
        model.benchRunner = { current, _, _ in
            checked.append(current.id)
            return result(current)
        }

        await model.benchAll(context: inProject ? .project(project) : .all)

        #expect(checked == [personal.id])
        #expect(model.benchResults[personal.id] != nil)
        #expect(!model.isBenching)
    }

    @Test(arguments: [false, true], [false, true])
    func queuesRecheckClaudeFolderTrustBetweenLaunches(automatic: Bool, revokeTrust: Bool) async {
        let preferences = Preferences(defaults: TestDefaults.make("bench-folder-trust"))
        preferences.firstLaunchDone = true
        preferences.autoBenchStdio = automatic
        let model = AppModel(preferences: preferences)
        let project = TestSandbox.tempDirectory("bench-folder-trust").path
        var servers = MCPScanner.fromJSONMap([
            "first": ["command": "/usr/bin/true"], "second": ["command": "/usr/bin/true"]
        ], agent: .claude, scope: .project, projectPath: project, pluginId: nil, sourceFile: project + "/.mcp.json")
        for index in servers.indices { servers[index].projectFolderTrusted = true }
        #expect(servers.filter(\.enabled).count == 2)
        model.inventory.mcpServers = servers
        var checked: [String] = []
        model.benchRunner = { [weak model] current, _, _ in
            checked.append(current.id)
            if revokeTrust, checked.count == 1, let model {
                // Approval by server name survives a folder trust change.
                for index in model.inventory.mcpServers.indices {
                    model.inventory.mcpServers[index].projectFolderTrusted = false
                }
            }
            return result(current)
        }

        if automatic { await model.autoBenchIfNeeded() }
        else { await model.benchAll(context: .project(project)) }

        #expect(checked == servers.prefix(revokeTrust ? 1 : 2).map(\.id))
        #expect(!model.isBenching)
    }

    @Test func disablingAutomaticChecksStillAllowsADeliberateBench() async {
        let domain = TestSandbox.defaultsDomain("manual-bench")
        let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = Preferences(defaults: defaults)
        preferences.autoBenchStdio = false
        let model = AppModel(preferences: preferences)
        let servers = [server("first"), server("second")]
        var checked: [String] = []
        model.benchRunner = { current, _, _ in
            checked.append(current.id)
            return result(current)
        }

        await model.bench(servers)

        #expect(checked == servers.map(\.id))
        #expect(!model.isBenching)
    }

    @Test(arguments: [false, true])
    func aCancelledBenchStartsNoMoreServersOrSavesACancellationResult(cancelBeforeStarting: Bool) async {
        let defaults = MemoryDefaults(suiteName: TestSandbox.defaultsDomain("cancel-bench"))!
        let model = AppModel(preferences: Preferences(defaults: defaults))
        var checked: [String] = []
        model.benchRunner = { current, _, _ in
            checked.append(current.id)
            withUnsafeCurrentTask { $0?.cancel() }
            return result(current)
        }
        let task = Task {
            if cancelBeforeStarting { withUnsafeCurrentTask { $0?.cancel() } }
            await model.bench([server("first"), server("second")])
        }
        await task.value

        #expect(checked.count == (cancelBeforeStarting ? 0 : 1))
        #expect(model.benchResults.isEmpty)
        #expect(!model.isBenching)
    }
}

@MainActor
@Suite(.sandboxedWrites)
struct AppAuditOctoberTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    @Test func aStoreWindowMismatchCannotVerifyAFixOrDiscardAReview() async {
        let domain = TestSandbox.defaultsDomain("mismatched-evidence")
        let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let model = AppModel(preferences: Preferences(defaults: defaults),
                             reviews: FindingReviewStore(file: TestSandbox.tempDirectory("mismatched-evidence")
                                .appending(path: "reviews.json")))
        model.inventory.scannedAt = now
        var coverage = SessionCoverage()
        coverage.storeWindowMismatch = true
        model.sessions.coverage[.codex] = coverage
        let id = "mcp.unused.codex.fixture"
        let record = FixRecord(id: "fixture", appliedAt: now.addingTimeInterval(-60), fixID: "fixture",
                               fixLabel: "Disable unused server", findingID: id, findingTitle: nil,
                               agent: .codex, writes: [], metrics: [], before: [], after: [])
        let finding = DoctorFinding(id: id, severity: .medium, category: .hygiene, agent: .codex,
                                    title: "Unused server", detail: "Fixture", evidence: [], paths: [], fixes: [], reclaimBytes: nil)
        await model.markReviewed([finding], at: now)
        let review = model.reviews[id]

        #expect(FixVerification.check(record, source: model.metricSource(), undo: .available)
                == .couldNotVerify("Codex session evidence was incomplete in the recheck."))
        await model.publish([])
        #expect(model.reviews[id] == review)

        model.sessions.coverage[.codex]?.storeWindowMismatch = false
        #expect(FixVerification.check(record, source: model.metricSource(), undo: .available) == .complete)
        await model.publish([])
        #expect(model.reviews[id] == nil)
    }

    @Test(arguments: ["newer-reading", "refresh", "cancel"])
    func anObsoleteQuotaPollCannotReplaceTheCurrentReading(_ interruption: String) async {
        let domain = TestSandbox.defaultsDomain("quota-poll-order")
        let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = Preferences(defaults: defaults)
        preferences.notifyQuota = false
        let model = AppModel(preferences: preferences)
        let initial = reading(used: 10), stale = reading(used: 85), current = reading(used: 20)
        await model.applyQuota(initial)
        model.quotaPollReader = { _, _ in
            switch interruption {
            case "newer-reading": await model.applyQuota(current)
            case "refresh": await MainActor.run { model.isRefreshing = true }
            default: withUnsafeCurrentTask { $0?.cancel() }
            }
            return stale
        }
        let poll = Task { await model.pollQuota() }
        await poll.value
        #expect(model.quota.windows == (interruption == "newer-reading" ? current.windows : initial.windows))
    }

    private func reading(used: Double, resetIn: TimeInterval = 3_600) -> QuotaSnapshot {
        let window = QuotaWindow(agent: .claude, label: "5-hour", usedPercent: used,
                                 resetsAt: now.addingTimeInterval(resetIn), windowSeconds: 18_000,
                                 fetchedAt: now, plan: nil, source: "fixture", note: nil,
                                 key: "five_hour", isActive: true)
        return QuotaSnapshot(windows: [window], readAt: now)
    }

    @Test func aPollDuringAResetPostCancelsTheSupersededReset() async throws {
        let domain = TestSandbox.defaultsDomain("quota-post-race")
        let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = Preferences(defaults: defaults)
        preferences.firstLaunchDone = true
        let model = AppModel(preferences: preferences)
        model.quotaDisplayDate = now
        model.noticeStore = QuotaNoticeStore(file: TestSandbox.tempDirectory("quota-post-race")
            .appending(path: "notices.json"))
        let delivery = UpdatingQuotaNoticeDelivery()
        model.noticeDelivery = delivery
        let updated = reading(used: 97, resetIn: 18_000)
        await delivery.updateDuringResetPost { await model.notifyQuota(updated) }

        await model.notifyQuota(reading(used: 85))

        let posted = await delivery.posted
        #expect(posted.map(\.kind) == [.low, .reset, .exhausted, .reset])
        let previousReset = try #require(posted.first { $0.kind == .reset })
        #expect(await delivery.cancelled == [previousReset.id])
        #expect(model.noticeLedger.scheduled.count == 1)
        #expect(model.noticeLedger.scheduled.values.first == updated.windows.first?.resetsAt)
        #expect(await model.noticeStore.load() == model.noticeLedger)
    }

    @Test(arguments: [10.0, 97.0])
    func aPollDuringThePermissionPromptReplacesTheOldDecision(_ updatedUse: Double) async {
        let domain = TestSandbox.defaultsDomain("quota-race")
        let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = Preferences(defaults: defaults)
        preferences.firstLaunchDone = true
        let model = AppModel(preferences: preferences)
        model.quotaDisplayDate = now
        model.noticeStore = QuotaNoticeStore(file: TestSandbox.tempDirectory("quota-permission-race")
            .appending(path: "notices.json"))
        let delivery = UpdatingQuotaNoticeDelivery()
        model.noticeDelivery = delivery
        let updated = reading(used: updatedUse, resetIn: 18_000)
        await delivery.updateDuringAuthorization {
            await model.notifyQuota(updated)
        }

        await model.notifyQuota(reading(used: 85))

        let posted = await delivery.posted
        if updatedUse < 80 {
            #expect(posted.isEmpty, "the window refilled while macOS was asking for permission")
            #expect(model.noticeLedger.delivered.isEmpty)
            #expect(model.noticeLedger.scheduled.isEmpty)
        } else {
            #expect(posted.map(\.kind) == [.exhausted, .reset])
            #expect(posted.first?.body.contains("3% left") == true)
            #expect(posted.last?.deliverAt == updated.windows.first?.resetsAt)
        }
        #expect(await model.noticeStore.load() == model.noticeLedger)
    }
}
