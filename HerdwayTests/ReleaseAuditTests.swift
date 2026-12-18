import Foundation
import Testing
@testable import Herdway

@Suite struct ReleaseDateAuditTests {
    @Test(arguments: [(-4 * 3_600, "10:42"), (-7 * 3_600, "7:42")])
    func relativeDayAndClockUseTheSameTimeZone(_ offset: Int, _ clock: String) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: offset))
        let date = try #require(ISO8601DateFormatter().date(from: "2026-10-03T14:42:00Z"))
        let today = HandoffCopy.asOf(date, now: date.addingTimeInterval(60), calendar: calendar)
        let yesterday = Format.shortDate(date, now: date.addingTimeInterval(86_400), calendar: calendar)
        #expect(today.contains(clock))
        #expect(yesterday.hasPrefix("Yesterday, ") && yesterday.contains(clock))
    }
}

@Suite struct ReleasePricingAuditTests {
    @Test(arguments: ["gpt-4ocean", "gpt-6-solitude", "claude-opus-5experimental", "o3custom"])
    func aModelNameMustEndAtARecognizedBoundary(_ model: String) {
        #expect(Pricing.price(for: model) == nil)
        #expect(Pricing.fastPrice(for: model) == nil)
    }

    @Test(arguments: ["gpt-6-sol", "gpt-6-sol-2026-08-06", "gpt-6-sol_latest", "gpt-6-sol@2026-08-06", "gpt-6-sol[1m]", "gpt-6-sol:latest", "openai/gpt-6-sol"])
    func knownModelLabelsKeepTheirPrice(_ model: String) throws {
        let price = try #require(Pricing.price(for: "gpt-6-sol"))
        #expect(Pricing.price(for: model) == price)
    }
}

@Suite(.sandboxedWrites) struct ReleaseInventoryAuditTests {
    @Test func anHTTPServerCanBeFoundByItsVisibleEndpoint() {
        let server = MCPScanner.record(name: "research", fields: MCPFields(json: ["url": "https://docs.example.invalid/mcp?token=fixture-secret"]),
                                       agent: .cursor, scope: .user, projectPath: nil, pluginId: nil,
                                       sourceFile: "/fixture/mcp.json", enabled: true, enabledReason: nil)
        var inventory = Inventory(); inventory.mcpServers = [server]
        var browser = CapabilityBrowserState()
        for query in ["docs.example.invalid", "/mcp", "research docs.example.invalid"] {
            browser.searches[.mcp] = query
            #expect(inventory.mcpRows(browser: browser, context: .all).map(\.id) == [server.id])
        }
        browser.searches[.mcp] = "fixture-secret"
        #expect(inventory.mcpRows(browser: browser, context: .all).isEmpty)
    }

    @MainActor @Test func everySharedSkillSourceCanBeSearchedAsADisplayedHomePath() {
        var skill = InventoryFixture.skill("review")
        skill.sourceBindings = [".claude/skills/review", ".agents/skills/review"].map { suffix in
            let path = FS.home.appending(path: suffix).path
            return SkillSourceBinding(agent: .claude, scope: .user, path: path, skillFilePath: path + "/SKILL.md",
                                      physicalPath: skill.skillFilePath, surface: "fixture")
        }
        var inventory = Inventory(); inventory.skills = [skill]
        var browser = CapabilityBrowserState()
        for query in ["~/.claude/skills/review", "~/.agents/skills/review", "review ~/.agents"] {
            browser.searches[.skills] = query
            #expect(inventory.skillRows(browser: browser, context: .all).map(\.id) == [skill.id])
        }
    }
}

private actor ReleaseNoticeDelivery: NoticeDelivery {
    var asked = false
    var posted: [QuotaNotice] = []
    private var answer: CheckedContinuation<Bool, Never>?
    func authorization() async -> NoticeAuthorization { .allowed }
    func requestAuthorization() async -> Bool {
        asked = true
        return await withCheckedContinuation { answer = $0 }
    }
    func allow() { answer?.resume(returning: true); answer = nil }
    func post(_ notice: QuotaNotice) async -> Bool { posted.append(notice); return true }
    func cancel(_ ids: [String]) async {}
}

@MainActor @Suite(.sandboxedWrites) struct ReleaseNotificationAuditTests {
    @Test(arguments: [false, true])
    func quotaWarningsAreRecheckedAfterThePermissionDialog(_ resetDuringPrompt: Bool) async throws {
        let prefs = Preferences(defaults: InMemoryDefaults())
        prefs.firstLaunchDone = true
        let model = AppModel(preferences: prefs)
        let delivery = ReleaseNoticeDelivery()
        model.noticeDelivery = delivery
        model.noticeStore = QuotaNoticeStore(file: TestSandbox.tempDirectory("release-notices").appending(path: "notices.json"))
        let now = Date()
        model.quotaDisplayDate = now
        let window = QuotaWindow(agent: .claude, label: "5-hour", usedPercent: 90,
                                 resetsAt: now.addingTimeInterval(resetDuringPrompt ? 60 : 18_000), windowSeconds: 18_000,
                                 fetchedAt: now, plan: nil, source: "fixture", key: "session")
        let request = Task { await model.notifyQuota(QuotaSnapshot(windows: [window])) }
        for _ in 0..<200 {
            if await delivery.asked { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await delivery.asked)
        // The UI's quota clock moves while the system's permission question is still open.
        model.quotaDisplayDate = now.addingTimeInterval(resetDuringPrompt ? 120 : QuotaNotifier.freshness + 1)
        await delivery.allow()
        await request.value
        #expect(await delivery.posted.isEmpty)
        #expect(model.noticeLedger.delivered.isEmpty)
        #expect(model.noticeLedger.scheduled.isEmpty)
    }
}

@Suite(.sandboxedWrites) struct ReleaseCleanupAuditTests {
    @Test(arguments: ["file", "folder", "symlink", "nested"])
    func unchangedCleanupItemsStillMoveToTrash(_ kind: String) async throws {
        let root = TestSandbox.tempDirectory("release-unchanged-cleanup")
        let item = root.appending(path: kind)
        let target = root.appending(path: "target.txt")
        try Data("keep".utf8).write(to: target)
        switch kind {
        case "folder", "nested":
            try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
            try Data("cache".utf8).write(to: item.appending(path: "cache.txt"))
        case "symlink": try FileManager.default.createSymbolicLink(at: item, withDestinationURL: target)
        default: try Data("cache".utf8).write(to: item)
        }
        let actionKind: FixKind = kind == "nested" ? .trashMany(paths: [item.appending(path: "cache.txt").path, item.path]) : .trash(path: item.path)
        let plan = try FixPlanner.plan(FixAction(label: "Move to Trash", kind: actionKind), finding: nil)
        let recorder = WriteRecorder()
        defer {
            for write in recorder.recorded {
                if let path = write.trashPath { try? FileManager.default.removeItem(atPath: path) }
            }
        }
        try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
        #expect(!FixPlanner.isPresent(item))
        #expect(FS.readString(target) == "keep")
        #expect(recorder.recorded.count == plan.trash.count)
    }

    @Test(arguments: [false, true])
    func cleanupRefusesAFileChangedSinceItsPreview(_ replacement: Bool) async throws {
        let root = TestSandbox.tempDirectory("release-cleanup")
        let first = root.appending(path: "first.log")
        let changed = root.appending(path: "changed.log")
        try Data("first".utf8).write(to: first)
        try Data("old".utf8).write(to: changed)
        let plan = try FixPlanner.plan(FixAction(label: "Move to Trash", kind: .trashMany(paths: [first.path, changed.path])), finding: nil)
        if replacement { try FileManager.default.moveItem(at: changed, to: root.appending(path: "original.log")) }
        let contents = replacement ? "old" : "new contents"
        try Data(contents.utf8).write(to: changed)
        let recorder = WriteRecorder()
        defer {
            // Clean up only fixture files if the regression moves them unexpectedly.
            for write in recorder.recorded {
                if let path = write.trashPath { try? FileManager.default.removeItem(atPath: path) }
            }
        }
        await #expect(throws: FixPlanner.Stale.self) {
            try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
        }
        #expect(FS.exists(first))
        #expect(FS.readString(changed) == contents)
        #expect(recorder.recorded.isEmpty)
    }
}
