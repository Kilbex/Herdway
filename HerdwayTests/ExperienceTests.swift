import Testing
import Foundation
import SwiftUI
import AppKit
@testable import Herdway

// Regressions for docs/EXPERIENCE_PLAN.md (T69–T74): calm by default, one answer at a time, nothing lost.

// MARK: - T74 · Keep your history

/// Claude Code deletes a transcript once it is `cleanupPeriodDays` old. The finding offers Claude Code's own
/// switch — never a value at or below the one in force — through the ordinary previewed, undoable settings write.
@Suite(.sandboxedWrites)
struct KeepHistoryTests {
    private func day(_ n: Double, from now: Date = Date()) -> Date { now.addingTimeInterval(-n * 86_400) }

    private func session(_ id: String, daysAgo: Double, bytes: Int64 = 1_000_000, parent: String? = nil) -> SessionRecord {
        var r = SessionRecord(agent: .claude, sessionId: id, projectPath: "/p", title: id, firstPrompt: "",
                              startedAt: day(daysAgo + 0.1), endedAt: day(daysAgo), models: [], usage: TokenUsage(),
                              costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                              skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                              firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                              transcriptPath: "/t/\(id).jsonl", transcriptBytes: bytes, cliVersion: nil, gitBranch: nil,
                              isSubagent: parent != nil, source: nil, resumeCommand: nil)
        r.parentSessionId = parent
        return r
    }

    private func index(retention: Int?, isDefault: Bool = true, source: String = "/fixture/.claude/settings.json",
                       sessions: [SessionRecord] = []) -> SessionIndex {
        var cov = SessionCoverage()
        cov.filesSeen = max(1, sessions.count)
        cov.filesIndexed = max(1, sessions.count)
        cov.storeOldest = day(29)
        cov.retentionDays = retention
        cov.retentionIsDefault = isDefault
        cov.retentionSource = source
        var idx = SessionIndex()
        idx.coverage = [.claude: cov]
        idx.sessions = sessions
        idx.requestedHistoryDays = 90
        return idx
    }

    private func finding(_ idx: SessionIndex) async -> DoctorFinding? {
        await DoctorEngine().diagnose(inventory: Inventory(), sessions: idx, forecasts: [:], bench: [:], disk: DiskReport())
            .first { $0.id == "history.retention.claude" }
    }

    private func keepValues(_ f: DoctorFinding?) -> [String] {
        (f?.fixes ?? []).compactMap {
            if case .claudeSetting(_, let key, let value) = $0.kind, key == "cleanupPeriodDays" { return value }
            return nil
        }
    }

    /// Unset (30), 60, 90 and 365: only values above the one in force, and nothing once the window fits.
    @Test func optionsAreAlwaysLongerThanTheRetentionInForce() async {
        #expect(keepValues(await finding(index(retention: 30))) == ["90", "365"])
        #expect(keepValues(await finding(index(retention: 60, isDefault: false))) == ["90", "365"])
        #expect(await finding(index(retention: 90, isDefault: false)) == nil)
        #expect(await finding(index(retention: 365, isDefault: false)) == nil)
        #expect(DoctorEngine.retentionOptions(current: 30) == [90, 365])
        #expect(DoctorEngine.retentionOptions(current: 89) == [90, 365])
        #expect(DoctorEngine.retentionOptions(current: 90) == [365])
        #expect(DoctorEngine.retentionOptions(current: 365) == [])
        #expect(DoctorEngine.retentionOptions(current: 3650) == [])
    }

    /// The fix writes the file the retention was read from — `settings.local.json` when that is where the key
    /// lives — and the labels say what is kept, not which number is typed.
    @Test func theFixWritesTheFileTheRetentionCameFrom() async throws {
        let f = try #require(await finding(index(retention: 45, isDefault: false, source: "/fixture/.claude/settings.local.json")))
        let keep = f.fixes.filter { if case .claudeSetting = $0.kind { true } else { false } }
        #expect(keep.map(\.label) == ["Keep transcripts 90 days", "Keep transcripts 1 year"])
        for fix in keep {
            guard case .claudeSetting(let file, _, _) = fix.kind else { continue }
            #expect(file == "/fixture/.claude/settings.local.json")
        }
        #expect(f.disposition == .changes)
        #expect(f.title == "Claude Code deletes transcripts after 45 days")
    }

    /// "When you have time" only while the default is about to delete sessions; a quiet or chosen retention
    /// stays "for awareness". Sessions exactly at the seven-day edge count; a day younger does not.
    @Test func severityRisesOnlyWhenTheDefaultIsAboutToDeleteSessions() async throws {
        let edge = [session("a", daysAgo: 23.01), session("b", daysAgo: 29), session("c", daysAgo: 21.9)]
        #expect(DoctorEngine.sessionsNearingDeletion(edge, retentionDays: 30) == 2)
        // A spawned run is part of its session, not a second session to lose.
        #expect(DoctorEngine.sessionsNearingDeletion(edge + [session("child", daysAgo: 29, parent: "b")], retentionDays: 30) == 2)

        let expiring = try #require(await finding(index(retention: 30, sessions: edge)))
        #expect(expiring.severity == .low)
        #expect(expiring.detail.hasPrefix("2 of your sessions reach that age within 7 days."))
        #expect(expiring.evidence.first == "2 sessions reach 30 days old within 7 days")

        let one = try #require(await finding(index(retention: 30, sessions: [session("b", daysAgo: 29)])))
        #expect(one.detail.hasPrefix("One of your sessions reaches that age within 7 days."))

        let quiet = try #require(await finding(index(retention: 30, sessions: [session("c", daysAgo: 2)])))
        #expect(quiet.severity == .info)
        #expect(!quiet.detail.contains("of your sessions"))

        let chosen = try #require(await finding(index(retention: 30, isDefault: false, sessions: edge)))
        #expect(chosen.severity == .info)
    }

    /// The preview says what is kept, what it costs on disk at this Mac's rate, that the conversations stay here
    /// longer — and never that anything already deleted comes back.
    @Test func thePreviewStatesTheCostAndNeverPromisesRecovery() async throws {
        // 30 MB over the last 30 days: 1 MB a day.
        let records = (0..<30).map { session("s\($0)", daysAgo: Double($0) + 0.5) }
        #expect(DoctorEngine.transcriptBytesPerDay(records, retentionDays: 30, storeDepthDays: 30) == 1_000_000)
        // A store only ten days deep is a ten-day rate, not thirty days' bytes spread over thirty.
        #expect(DoctorEngine.transcriptBytesPerDay(Array(records.prefix(10)), retentionDays: 30, storeDepthDays: 10) == 1_000_000)
        #expect(DoctorEngine.transcriptBytesPerDay([], retentionDays: 30, storeDepthDays: 10) == nil)

        let f = try #require(await finding(index(retention: 30, sessions: records)))
        let year = try #require(f.fixes.first { $0.label == "Keep transcripts 1 year" })
        let effect = try #require(year.effect)
        #expect(effect.contains("until it is 1 year old instead of 30 days"))
        #expect(effect.contains("about \(Format.bytes(1_000_000)) of transcripts a day"))
        #expect(effect.contains("about \(Format.bytes(335_000_000)) more on disk"))
        #expect(effect.contains("stay on this Mac for that long"))
        #expect(effect.contains("already deleted do not come back"))
        for text in [f.title, f.detail, effect] + f.fixes.compactMap(\.effect) {
            #expect(!text.localizedCaseInsensitiveContains("recover"))
            #expect(!text.localizedCaseInsensitiveContains("restore"))
        }
        let unmeasured = DoctorEngine.retentionEffect(from: 30, to: 90, bytesPerDay: nil)
        #expect(unmeasured.contains("could not measure"))
    }

    /// Preview → apply → Undo on a real file: one changed line, the rest of the file untouched, and Undo puts
    /// back the exact bytes.
    @Test func applyIsOneLineAndUndoRestoresTheBytes() async throws {
        let dir = TestSandbox.tempDirectory("keep-history")
        let file = dir.appending(path: "settings.json")
        let original = """
        {
          "model": "opus",
          "cleanupPeriodDays": 30
        }

        """
        try Data(original.utf8).write(to: file)
        let fix = FixAction(label: "Keep transcripts 1 year",
                            kind: .claudeSetting(file: file.path, key: "cleanupPeriodDays", jsonValue: "365"),
                            effect: DoctorEngine.retentionEffect(from: 30, to: 365, bytesPerDay: 1_000_000))
        let plan = try FixPlanner.plan(fix, finding: nil)
        #expect(plan.effect == fix.effect)
        let diff = try #require(plan.files.first).diff
        #expect(diff.added == 1 && diff.removed == 1)
        #expect(diff.hunks.first?.lines.contains { $0.op == .add && $0.text.contains("\"cleanupPeriodDays\": 365") } == true)

        let recorder = WriteRecorder()
        try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
        #expect(ClaudeConfig.retention(home: dir).days == 365)
        let record = FixRecord.applied(fix, label: fix.label, finding: nil, writes: recorder.recorded, metrics: [], before: [])
        _ = try UndoExecutor.undo(record)
        #expect(try Data(contentsOf: file) == Data(original.utf8))
        #expect(ClaudeConfig.retention(home: dir).days == 30)
    }

    /// The preview a person reads before keeping transcripts longer, drawn for review.
    @Test @MainActor func theRetentionPreviewRenders() throws {
        let dir = TestSandbox.tempDirectory("keep-history-preview")
        let file = dir.appending(path: "settings.json")
        try Data("{\n  \"model\": \"opus\"\n}\n".utf8).write(to: file)
        let fix = FixAction(label: "Keep transcripts 1 year",
                            kind: .claudeSetting(file: file.path, key: "cleanupPeriodDays", jsonValue: "365"),
                            effect: DoctorEngine.retentionEffect(from: 30, to: 365, bytesPerDay: 41_000_000))
        let finding = DoctorFinding(id: "history.retention.claude", severity: .low, category: .config, agent: .claude,
                                    title: "Claude Code deletes transcripts after 30 days", detail: "", evidence: [], paths: [],
                                    fixes: [fix], reclaimBytes: nil, limitation: .deletedHistory)
        let plan = try FixPlanner.plan(fix, finding: finding)
        let (model, _, _) = reviewModel("retention-preview")
        for scheme in [ColorScheme.light, .dark] {
            try renderForReview(ChangePreviewSheet(plan: plan).environmentObject(model).preferredColorScheme(scheme),
                                size: NSSize(width: 660, height: 560), name: "experience-retention-preview-\(scheme)")
        }
    }

    /// A settings file that does not exist yet is created holding only the key.
    @Test func anAbsentSettingsFileIsCreatedWithOnlyTheKey() throws {
        let dir = TestSandbox.tempDirectory("keep-history-new")
        let file = dir.appending(path: "settings.json").path
        let plan = try FixPlanner.plan(FixAction(label: "Keep transcripts 90 days",
                                                 kind: .claudeSetting(file: file, key: "cleanupPeriodDays", jsonValue: "90")), finding: nil)
        let change = try #require(plan.files.first)
        #expect(change.creates)
        #expect((JSONC.parse(Data(change.after.utf8)) as? [String: Any])?["cleanupPeriodDays"] as? Int == 90)
    }
}

// MARK: - T69 · Calm Doctor

private func triageFinding(_ id: String, _ severity: FindingSeverity, fixes: [FixAction] = [],
                           limitation: FindingLimitation? = nil, detail: String = "") -> DoctorFinding {
    DoctorFinding(id: id, severity: severity, category: .config, agent: .claude, title: id, detail: detail,
                  evidence: [], paths: [], fixes: fixes, reclaimBytes: nil, limitation: limitation)
}

private let settingFix = FixAction(label: "Change", kind: .claudeSetting(file: "/fixture/settings.json", key: "k", jsonValue: "1"))

@MainActor
private func reviewModel(_ purpose: String) -> (AppModel, FindingReviewStore, URL) {
    let file = TestSandbox.tempDirectory("reviews-\(purpose)").appending(path: "finding-reviews-v1.json")
    let store = FindingReviewStore(file: file)
    // Registration domain only, which is memory: a suite written through `Preferences` leaves a plist behind.
    let defaults = MemoryDefaults(suiteName: TestSandbox.defaultsDomain("reviews"))!
    defaults.set((try? JSONEncoder().encode(Preferences.Stored())) ?? Data(), forKey: "herdway.preferences.v1")
    return (AppModel(preferences: Preferences(defaults: defaults), reviews: store), store, file)
}

@Suite(.sandboxedWrites)
struct CalmDoctorTests {
    /// Three words for three buckets, from severity and what the person can do — never from the title.
    @Test func everyFindingLandsInExactlyOneBucket() {
        #expect(FindingBucket.of(triageFinding("h", .high, fixes: [settingFix])) == .needsYou)
        #expect(FindingBucket.of(triageFinding("c", .critical)) == .needsYou)
        // High, but it only explains a limit: the badge is for things a person can act on.
        #expect(FindingBucket.of(triageFinding("q", .high, limitation: .vendorQuota)) == .forAwareness)
        #expect(FindingBucket.of(triageFinding("m", .medium)) == .whenYouHaveTime)
        #expect(FindingBucket.of(triageFinding("l", .low, fixes: [settingFix])) == .whenYouHaveTime)
        #expect(FindingBucket.of(triageFinding("i", .info, fixes: [settingFix])) == .forAwareness)
        #expect(FindingBucket.needsYou.phrase(1) == "1 needs you")
        #expect(FindingBucket.needsYou.phrase(6) == "6 need you")
        #expect(FindingBucket.whenYouHaveTime.phrase(24) == "24 when you have time")
        #expect(FindingBucket.forAwareness.phrase(16) == "16 for awareness")
    }

    /// Review → the count goes down; the finding becomes more severe → it comes back.
    @Test func aReviewHoldsUntilTheFindingBecomesMoreSevere() {
        let medium = triageFinding("a", .medium)
        let reviews = ["a": FindingReview(severity: .medium, reviewedAt: Date())]
        #expect(FindingReviews.bucket(medium, reviews: [:]) == .whenYouHaveTime)
        #expect(FindingReviews.bucket(medium, reviews: reviews) == nil)
        let risen = triageFinding("a", .high)
        #expect(FindingReviews.bucket(risen, reviews: reviews) == .needsYou)
        // Once risen, the review is gone for good: falling back does not hide it again.
        let after = FindingReviews.reconciled(reviews, with: [risen], unreadablePaths: [], incompleteAgents: [])
        #expect(after.isEmpty)
        #expect(FindingReviews.bucket(medium, reviews: after) == .whenYouHaveTime)
        // A finding that becomes less severe stays reviewed.
        #expect(FindingReviews.reconciled(reviews, with: [triageFinding("a", .low)], unreadablePaths: [], incompleteAgents: []) == reviews)
    }

    /// Gone from a scan that read its sources and back later → it returns. Gone from a scan that could not read
    /// *its* sources → the review is kept, so a read failure never brings a reviewed finding back as new — and a
    /// failure somewhere else on the Mac does not freeze every other review.
    @Test func disappearingCountsOnlyWhenItsOwnSourcesWereRead() {
        let at = Date()
        let reviews = ["hook": FindingReview(severity: .high, reviewedAt: at, agent: .claude, paths: ["/work/p/.claude/settings.json"]),
                       "codex": FindingReview(severity: .medium, reviewedAt: at, agent: .codex, paths: []),
                       "bare": FindingReview(severity: .medium, reviewedAt: at)]
        // Everything read: every absent finding's review goes.
        #expect(FindingReviews.reconciled(reviews, with: [], unreadablePaths: [], incompleteAgents: []).isEmpty)
        // Its folder could not be read: kept. A different folder failing does not keep it.
        let blocked = FindingReviews.reconciled(reviews, with: [], unreadablePaths: ["/work/p"], incompleteAgents: [])
        #expect(blocked.keys.sorted() == ["bare", "hook"])
        let elsewhere = FindingReviews.reconciled(reviews, with: [], unreadablePaths: ["/other"], incompleteAgents: [])
        #expect(elsewhere.keys.sorted() == ["bare"])
        // Its agent's sessions were incomplete: kept; another agent's were: gone.
        let codexIncomplete = FindingReviews.reconciled(reviews, with: [], unreadablePaths: [], incompleteAgents: [.codex])
        #expect(codexIncomplete.keys.sorted() == ["bare", "codex"])
        // A review naming neither path nor agent is judged by the whole scan.
        #expect(FindingReviews.reconciled(["bare": reviews["bare"]!], with: [], unreadablePaths: [], incompleteAgents: [.antigravity]).count == 1)
        // Forgotten, it counts again when it returns.
        let forgotten = FindingReviews.reconciled(reviews, with: [], unreadablePaths: [], incompleteAgents: [])
        #expect(FindingReviews.bucket(triageFinding("hook", .high), reviews: forgotten) == .needsYou)
    }

    /// Reviews survive a relaunch, and an unreadable file is set aside rather than overwritten.
    @Test func reviewsPersistAcrossStores() async throws {
        let dir = TestSandbox.tempDirectory("reviews-persist")
        let file = dir.appending(path: "finding-reviews-v1.json")
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        await FindingReviewStore(file: file).save(["a": FindingReview(severity: .high, reviewedAt: at)])
        let loaded = await FindingReviewStore(file: file).load()
        #expect(loaded == ["a": FindingReview(severity: .high, reviewedAt: at)])

        try Data("not json".utf8).write(to: file)
        #expect(await FindingReviewStore(file: file).load().isEmpty)
        #expect(FS.children(of: dir).contains { $0.lastPathComponent.hasPrefix("finding-reviews-v1.unreadable-") })
    }

    /// The badge reaches zero by reviewing alone — one finding, then a whole group — and Restore brings them back.
    @Test @MainActor func reviewingAloneBringsTheBadgeToZero() async {
        let (model, store, _) = reviewModel("zero")
        model.findings = [triageFinding("a", .high, fixes: [settingFix]), triageFinding("b", .critical),
                          triageFinding("c", .high), triageFinding("d", .medium), triageFinding("e", .info)]
        #expect(model.needsYouCount == 3)
        #expect(model.sidebarBadge(for: .doctor) == 3)
        await model.markReviewed([model.findings[0]])
        #expect(model.needsYouCount == 2)
        await model.markReviewed(Array(model.findings[1...2]))
        #expect(model.needsYouCount == 0)
        #expect(model.findingSummary == "1 when you have time · 1 for awareness")
        #expect(model.reviewedFindings.map(\.id) == ["b", "a", "c"])
        #expect(await store.load().keys.sorted() == ["a", "b", "c"])
        // A review remembers where its finding came from, for the rule above.
        #expect(model.reviews["a"]?.agent == .claude)

        await model.restoreReview([model.findings[1]])
        #expect(model.needsYouCount == 1)
        #expect(await store.load().keys.sorted() == ["a", "c"])
    }

    /// The listing budget is only ever raised: 1 % offers 2 and 4, 2 % offers 4 and 8, 4 % offers 8, 8 % nothing.
    @Test func listingBudgetStepsAreAboveTheValueInForce() {
        #expect(DoctorEngine.listingBudgetSteps(above: 0.01) == [0.02, 0.04])
        #expect(DoctorEngine.listingBudgetSteps(above: 0.02) == [0.04, 0.08])
        #expect(DoctorEngine.listingBudgetSteps(above: 0.04) == [0.08])
        #expect(DoctorEngine.listingBudgetSteps(above: 0.08) == [])
        #expect(DoctorEngine.listingBudgetSteps(above: 0.03) == [0.04, 0.08])
        #expect(DoctorEngine.jsonNumber(0.02) == "0.02")
        #expect(DoctorEngine.jsonNumber(0.08) == "0.08")
        #expect(DoctorEngine.jsonNumber(365) == "365")
    }

    /// A settings fix whose file already holds the value is not offered, however the number is spelled.
    @Test func aSettingAlreadyInForceIsNotOffered() throws {
        let dir = TestSandbox.tempDirectory("no-op-fix")
        let file = dir.appending(path: "settings.json")
        try Data(#"{"skillListingBudgetFraction": 0.02, "cleanupPeriodDays": 90}"#.utf8).write(to: file)
        let codex = CodexConfig(home: dir, configPath: dir.appending(path: "config.toml").path,
                                text: "[skills]\nmax_context_tokens = 5000\n")
        func setting(_ key: String, _ value: String) -> FixKind { .claudeSetting(file: file.path, key: key, jsonValue: value) }
        #expect(DoctorEngine.settingAlreadyInForce(setting("skillListingBudgetFraction", "0.02"), codex: codex))
        #expect(!DoctorEngine.settingAlreadyInForce(setting("skillListingBudgetFraction", "0.04"), codex: codex))
        #expect(DoctorEngine.settingAlreadyInForce(setting("cleanupPeriodDays", "90"), codex: codex))
        #expect(!DoctorEngine.settingAlreadyInForce(setting("cleanupPeriodDays", "365"), codex: codex))
        #expect(!DoctorEngine.settingAlreadyInForce(setting("absent", "1"), codex: codex))
        #expect(DoctorEngine.settingAlreadyInForce(.codexSetKey(table: "skills", key: "max_context_tokens", literal: "5000"), codex: codex))
        #expect(!DoctorEngine.settingAlreadyInForce(.codexSetKey(table: "skills", key: "max_context_tokens", literal: "6000"), codex: codex))
        #expect(!DoctorEngine.settingAlreadyInForce(.openInEditor(path: file.path), codex: codex))
    }
}

// MARK: - T70 · Next up and a finished change loop

@Suite(.sandboxedWrites)
struct NextUpTests {
    /// Next up is triage order over what is eligible: medium or higher, actionable, unreviewed — at most three.
    @Test func nextUpIsTriageOrderOverEligibleFindings() {
        let findings = [triageFinding("low", .low, fixes: [settingFix]),
                        triageFinding("med-review", .medium),
                        triageFinding("high-fix", .high, fixes: [settingFix]),
                        triageFinding("high-limit", .high, limitation: .vendorQuota),
                        triageFinding("crit", .critical),
                        triageFinding("med-fix", .medium, fixes: [settingFix]),
                        triageFinding("info", .info, fixes: [settingFix])]
        let eligible = findings.filter { $0.severity >= .medium && $0.disposition != .information }
        #expect(DoctorTriage.nextUp(findings, reviews: [:]).map(\.id) == DoctorTriage.ranked(eligible).prefix(3).map(\.id))
        #expect(DoctorTriage.nextUp(findings, reviews: [:]).map(\.id) == ["crit", "high-fix", "med-fix"])
        let reviewed = ["crit": FindingReview(severity: .critical, reviewedAt: Date())]
        #expect(DoctorTriage.nextUp(findings, reviews: reviewed).map(\.id) == ["high-fix", "med-fix", "med-review"])
        #expect(DoctorTriage.nextUp([triageFinding("low", .low)], reviews: [:]).isEmpty)
    }

    /// A card shows the finding's own first sentence; abbreviations, versions and file names stay inside it.
    @Test func theLeadSentenceIsTheFindingsOwnFirstSentence() {
        #expect(DoctorFinding.firstSentence(of: "Claude sees only their names. It may not pick them.") == "Claude sees only their names.")
        #expect(DoctorFinding.firstSentence(of: "Set in ~/.claude/settings.json, e.g. the budget. Then rescan.") == "Set in ~/.claude/settings.json, e.g. the budget.")
        #expect(DoctorFinding.firstSentence(of: "Codex 0.149.0 reads it. 12 skills are cut.") == "Codex 0.149.0 reads it.")
        #expect(DoctorFinding.firstSentence(of: "No full stop at all") == "No full stop at all")
        #expect(DoctorFinding.firstSentence(of: "") == "")
    }

    /// Reviewing the last Next-up item is a moment, once; reviewing when Next up was already empty is not.
    @Test @MainActor func emptyingNextUpByHandIsMarkedOnce() async {
        let (model, _, _) = reviewModel("tidy")
        model.findings = [triageFinding("a", .high, fixes: [settingFix]), triageFinding("b", .low)]
        #expect(model.nextUp.map(\.id) == ["a"])
        await model.markReviewed([model.findings[0]])
        #expect(model.nextUp.isEmpty)
        #expect(model.tidyMoments == 1)
        await model.markReviewed([model.findings[1]])
        #expect(model.tidyMoments == 1)
    }

    /// Edit ▸ Undo names the change, and a change taken back from its card leaves the stack. A Trash move or a
    /// process stop is never registered: neither is restored from a Herdway backup.
    @Test @MainActor func aSettingsChangeIsOnTheWindowsUndoStack() {
        let (model, _, _) = reviewModel("undo-stack")
        let manager = UndoManager()
        manager.groupsByEvent = false
        model.undoManager = manager
        manager.beginUndoGrouping()
        model.registerUndoForTesting(recordID: "r1", fix: FixAction(label: "Disable terraform server", kind: .codexMCPEnabled(name: "terraform", enabled: false)))
        manager.endUndoGrouping()
        #expect(manager.canUndo)
        #expect(manager.undoActionName == "Disable terraform server")

        // Outside any group on purpose: registering an action there would raise, so reaching the line after
        // them is itself the proof that neither registered anything.
        model.registerUndoForTesting(recordID: "r2", fix: FixAction(label: "Move to Trash", kind: .trash(path: "/fixture/x")))
        model.registerUndoForTesting(recordID: "r3", fix: FixAction(label: "Quit", kind: .terminateProcess(pid: 1, command: "x")))
        #expect(manager.undoActionName == "Disable terraform server")

        model.forgetUndoForTesting(recordID: "r1")
        #expect(!manager.canUndo)
    }
}

// MARK: - The Doctor, drawn

@MainActor
@Suite(.sandboxedWrites)
struct CalmDoctorLayoutTests {
    private func model(reviewAll: Bool) async -> AppModel {
        let (model, _, _) = reviewModel("layout-\(reviewAll)")
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.findings = [
            triageFinding("culled", .high, fixes: [FixAction(label: "Raise budget to 4%", kind: .claudeSetting(file: "/fixture/settings.json", key: "skillListingBudgetFraction", jsonValue: "0.04"))],
                          detail: "Claude sees only the names of release-train, cohort-metrics and three more, so it may not pick them. Claude Code keeps skill descriptions within 2% of the context window."),
            triageFinding("terraform", .high, fixes: [FixAction(label: "Disable in this project", kind: .codexMCPEnabled(name: "terraform", enabled: false))],
                          detail: "The configured launcher is missing from the login PATH. Review the path, or disable this server until you need it."),
            triageFinding("hooks", .medium, fixes: [FixAction(label: "Open hook script", kind: .openInEditor(path: "/fixture/hook.sh"))],
                          detail: "Recorded hooks reached 34.8 s in harbor-infra's last session. Their p95 is 1.48 s."),
            triageFinding("log-db", .low, detail: "logs_2.sqlite grows with every session."),
            triageFinding("quota", .high, limitation: .vendorQuota, detail: "A cached reading from the agent."),
            triageFinding("retention", .info, detail: "Claude Code removes a transcript once it is 30 days old."),
        ]
        if reviewAll { await model.markReviewed(model.findings) }
        return model
    }

    @Test func nextUpAndAllTidyFitAtBothSizes() async throws {
        for (reviewAll, name) in [(false, "next-up"), (true, "all-tidy")] {
            let m = await model(reviewAll: reviewAll)
            #expect(reviewAll ? m.needsYouCount == 0 : m.needsYouCount == 2)
            for scheme in [ColorScheme.light, .dark] {
                for size in [NSSize(width: 1180, height: 830), NSSize(width: 860, height: 700)] {
                    try renderForReview(DoctorView().environmentObject(m).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                        size: size, name: "experience-doctor-\(name)-\(scheme)-\(Int(size.width))")
                }
            }
        }
    }
}

/// Lays a view out in a titled window and, with `HERDWAY_UI_REVIEW_DIR` set, writes it out as a PNG.
@MainActor
func renderForReview<V: View>(_ root: V, size: NSSize, name: String) throws {
    let host = NSHostingView(rootView: root)
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.close() }
    for _ in 0..<4 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
    #expect(abs(host.frame.width - size.width) < 1, "\(name) did not fit its width")
    guard let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] else { return }
    let folder = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(Snapshotter.capture(window)).write(to: folder.appending(path: name + ".png"))
}

// MARK: - T71 · Runway

@Suite struct RunwayTests {
    private static var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }
    /// Monday 28 September 2026, noon UTC.
    private static let now = utc.date(from: DateComponents(year: 2026, month: 9, day: 28, hour: 12))!

    private func window(_ agent: AgentKind = .claude, label: String = "5-hour", used: Double, resetIn: TimeInterval? = 3 * 3600,
                        length: TimeInterval? = 18_000, readAgo: TimeInterval = 240, vendor: String? = nil) -> QuotaWindow {
        var w = QuotaWindow(agent: agent, label: label, usedPercent: used, resetsAt: resetIn.map { Self.now.addingTimeInterval($0) },
                            windowSeconds: length, fetchedAt: Self.now.addingTimeInterval(-readAgo), plan: nil,
                            source: "/fixture", note: nil, key: label)
        w.vendorSeverity = vendor
        return w
    }

    private func runway(_ w: QuotaWindow) -> QuotaRunway {
        QuotaRunway(QuotaReading(window: w, now: Self.now), calendar: Self.utc)
    }

    /// A 5-hour window three hours from its reset: an even pace leaves 60 % now.
    @Test func paceIsPositionAgainstAnEvenPace() {
        // The line is taken at the reading (four minutes ago here), not now: 3 h 4 m of 5 h is 61.3 %.
        let slower = runway(window(used: 20))
        #expect(abs((slower.evenPace ?? 0) - 61.33) < 0.01)
        #expect(slower.state == .slower)
        #expect(slower.sentence == "Slower than an even pace — room to spare")
        #expect(slower.tone == .calm)

        let even = runway(window(used: 43))
        #expect(even.state == .even)
        #expect(even.sentence == "About an even pace")

        let faster = runway(window(used: 56))
        #expect(faster.state == .faster(points: 17))
        #expect(faster.sentence == "Faster than an even pace — 17 points over")
        #expect(faster.tone == .caution)
        #expect(faster.resetClause == "resets 3 PM")
        #expect(faster.ageClause == "read 4m ago")
        // A reading 25 minutes old with 62 % left, three hours from the reset: "about even" against now, but six
        // points over against where the line stood when it was read — and use can only have grown since.
        #expect(runway(window(used: 38, readAgo: 25 * 60)).state == .faster(points: 6))
    }

    /// 7-day and weekly windows name the reset by weekday; the same even-pace arithmetic applies.
    @Test func longWindowsWorkTheSameWay() {
        // Three days and four hours of a seven-day window left: an even pace leaves ≈45 %.
        let week = runway(window(label: "7-day", used: 59, resetIn: 3 * 86_400 + 4 * 3600, length: 604_800))
        #expect(week.state == .faster(points: 4) || week.state == .even)
        #expect(week.resetClause == "resets Thu 4 PM")
        let codex = runway(window(.codex, label: "Weekly", used: 15, resetIn: 5 * 86_400, length: 604_800))
        #expect(codex.state == .slower)
        #expect(codex.resetClause == "resets Sat 12 PM")
        // Twenty hours ahead is tomorrow, and says so; a week ahead names the date, not a weekday that is today's.
        #expect(runway(window(label: "7-day", used: 10, resetIn: 20 * 3600, length: 604_800)).resetClause == "resets Tue 8 AM")
        #expect(runway(window(label: "7-day", used: 1, resetIn: 6.8 * 86_400, length: 604_800)).resetClause == "resets Oct 5, 7:12 AM")
        // Chosen by calendar days: from Monday 9:30 PM, next Monday 9 AM is a date, not "Mon 9 AM".
        let evening = Self.now.addingTimeInterval(9.5 * 3600)
        #expect(QuotaRunway.clock(evening.addingTimeInterval(6 * 86_400 + 11.5 * 3600), now: evening, calendar: Self.utc) == "Oct 5, 9 AM")
        #expect(QuotaRunway.clock(evening.addingTimeInterval(3 * 3600), now: evening, calendar: Self.utc) == "Tue 12:30 AM")
    }

    /// First match wins: reset passed, then old, then the vendor's own warning, then the pace.
    @Test func precedenceFollowsThePlan() {
        let reset = runway(window(used: 50, resetIn: -600))
        #expect(reset.state == .resetPassed)
        #expect(reset.sentence == "Reset at 11:50 AM — waiting for Claude Code's next reading")
        #expect(reset.remaining == nil)

        let old = runway(window(used: 20, readAgo: 2 * 3600))
        #expect(old.state == .old)
        #expect(old.sentence == "80% left as of 10 AM · resets 3 PM")
        #expect(old.isOld && old.tone == .neutral && old.paceLine == nil)

        // Nearly out wins over "faster" even when both are true.
        let nearly = runway(window(used: 96, resetIn: 4.5 * 3600))
        #expect(nearly.state == .nearlyOut)
        #expect(nearly.sentence == "4% left · resets 4:30 PM")
        #expect(nearly.paceLine == "Nearly used up")
        #expect(nearly.tone == .critical)

        let low = runway(window(used: 85))
        #expect(low.state == .low)
        #expect(low.sentence == "15% left · resets 3 PM")
        #expect(low.paceLine == "Running low")

        // The vendor's word counts as a warning at any percentage, and the percentage counts whatever the word.
        #expect(runway(window(used: 30, vendor: "warning")).state == .low)
        #expect(runway(window(used: 30, vendor: "critical")).state == .nearlyOut)
        #expect(runway(window(used: 97, vendor: "warning")).state == .nearlyOut)
        #expect(runway(window(used: 82, vendor: "normal")).state == .low)
    }

    /// No published length, no line to compare with: the percentage and the reset, and no pace word.
    @Test func aWindowWithoutALengthHasNoPace() {
        let r = runway(window(used: 20, length: nil))
        #expect(r.state == .noPace)
        #expect(r.evenPace == nil)
        #expect(r.sentence == "80% left · resets 3 PM")
        #expect(r.paceLine == nil)
        let unreadable = runway(window(used: .nan))
        #expect(unreadable.state == .noReading)
        #expect(unreadable.sentence.hasPrefix("No current reading"))
        // A reading stamped in the future is not current, and it is not given a pace.
        #expect(runway(window(used: 20, readAgo: -300)).state == .old)
    }

    /// Position, never prophecy: no "will", no run-out, no "empty", in any state.
    @Test func noSentenceForecasts() {
        let states = [window(used: 20), window(used: 43), window(used: 56), window(used: 85), window(used: 96),
                      window(used: 20, readAgo: 7200), window(used: 50, resetIn: -60), window(used: 20, length: nil)]
        for w in states {
            let r = runway(w)
            for text in [r.sentence, r.paceLine ?? ""] {
                for word in ["will", "empty", "run out", "runs out", "would"] {
                    #expect(!text.localizedCaseInsensitiveContains(word), "\(text)")
                }
            }
            // What the card prints under its number is the sentence VoiceOver reads, or a shorter form of it.
            let isPace: Bool = { if case .faster = r.state { return true }; return r.state == .even || r.state == .slower }()
            if let line = r.paceLine, isPace {
                #expect(line == r.sentence)
            }
        }
    }

    /// The header names the most urgent fresh window, says "On pace" only when every compared window is at or
    /// under the line, and says nothing about readings that are not current.
    @Test func theHeadlineNamesTheMostUrgentFreshWindow() {
        func readings(_ ws: [QuotaWindow]) -> [QuotaReading] { ws.map { QuotaReading(window: $0, now: Self.now) } }
        #expect(QuotaRunway.headline(readings([window(used: 20), window(.codex, label: "Weekly", used: 30, resetIn: 5 * 86_400, length: 604_800)])) == "On pace")
        #expect(QuotaRunway.headline(readings([window(used: 20), window(label: "7-day", used: 80.5, resetIn: 5 * 86_400, length: 604_800)]))
                == "Claude 7-day: 19% left")
        #expect(QuotaRunway.headline(readings([window(used: 56), window(.codex, label: "Weekly", used: 30, resetIn: 5 * 86_400, length: 604_800)]))
                == "Claude 5-hour: faster than an even pace")
        #expect(QuotaRunway.headline(readings([window(used: 20, readAgo: 7200)])) == nil)
        #expect(QuotaRunway.headline(readings([window(used: 20, length: nil)])) == nil)
        #expect(OverviewGreeting.status(runway: "On pace", agentsInUse: nil, liveSessions: 1, needYou: 0)
                == "On pace · 1 session live · nothing needs you")
    }
}

// MARK: - T72 · First minute

@Suite struct FirstMinuteTests {
    /// The welcome shows at most 90 words before anything is expanded — for the longest case, every agent found
    /// and every folder about to be asked for — and everything it used to say is still one click away, verbatim.
    @Test func theWelcomeIsShortAndLosesNothing() {
        let visible = WelcomeCopy.visible(agents: AgentKind.allCases, folders: Set(ProtectedFolder.allCases))
        let words = visible.joined(separator: " ").split(whereSeparator: \.isWhitespace).count
        #expect(words <= 90, "\(words) visible words")
        let details = WelcomeCopy.details(agents: [.claude, .codex], folders: [.documents])
        #expect(details == [WelcomeCopy.agents([.claude, .codex]), WelcomeCopy.folders([.documents]),
                            WelcomeCopy.changes, WelcomeCopy.network, WelcomeCopy.git, WelcomeCopy.notices, WelcomeCopy.bench])
        // What a scan runs in a project's own folder is said before the first scan runs it (HANDOFF_PLAN T99).
        #expect(WelcomeCopy.git.contains("read-only") && WelcomeCopy.git.contains("never writes to git") && WelcomeCopy.git.contains("Settings ▸ General"))
        #expect(WelcomeCopy.found([.claude, .codex]) == "Found: Claude Code and Codex")
        #expect(WelcomeCopy.found([]).contains("fills in once one has run"))
        #expect(WelcomeCopy.next([]) == "Herdway indexes session history on this Mac.")
        #expect(WelcomeCopy.next([.documents, .desktop]) == "macOS may ask about Desktop and Documents next.")
    }

    /// Each step says what its phase is doing, then what it found — never an emptiness before the phase reports.
    @Test func theChecklistTicksOverFromThePhases() {
        func phases(_ done: [ScanPhase], running: ScanPhase? = nil, detail: String = "") -> [ScanPhase: PhaseProgress] {
            var p: [ScanPhase: PhaseProgress] = [:]
            for d in done { p[d] = PhaseProgress(state: .done(0.1)) }
            if let running { p[running] = PhaseProgress(state: .running, detail: detail) }
            return p
        }
        let start = ScanChecklist.steps(phases: phases([], running: .quota), quotaWindows: 0, sessions: 0, projects: 0, agents: [], findings: "")
        #expect(start.map(\.status) == [.running, .waiting, .waiting, .waiting])
        #expect(start.map(\.text) == ["Reading quota windows…", "Indexing sessions…", "Scanning agent folders…", "Checking your setup…"])
        for claim in ScanCopy.emptyClaims { #expect(!start.map(\.text).contains { $0.contains(claim) }) }

        let mid = ScanChecklist.steps(phases: phases([.quota, .permissions], running: .sessions, detail: "Indexing Claude sessions (16/376)…"),
                                      quotaWindows: 2, sessions: 0, projects: 0, agents: [], findings: "")
        #expect(mid[0] == .init(id: "quota", status: .done, text: "Read 2 quota windows"))
        #expect(mid[1] == .init(id: "sessions", status: .running, text: "Indexing Claude sessions (16/376)…"))

        let end = ScanChecklist.steps(phases: phases(ScanPhase.allCases), quotaWindows: 1, sessions: 48, projects: 6,
                                      agents: [.claude, .codex], findings: "2 need you · 3 when you have time")
        #expect(end.map(\.status) == [.done, .done, .done, .done])
        #expect(end.map(\.text) == ["Read 1 quota window", "48 sessions in 6 projects", "Found Claude Code and Codex", "2 need you · 3 when you have time"])
    }

    /// An empty home is told what each agent unlocks, from the readers' own capability flags.
    @Test func eachAgentSaysWhatItUnlocks() {
        #expect(SupportedAgentsCard.unlocks(.claude) == "Sessions, quota and setup")
        #expect(SupportedAgentsCard.unlocks(.codex) == "Sessions, quota and setup")
        #expect(SupportedAgentsCard.unlocks(.cursor) == "Sessions and setup")
        #expect(SupportedAgentsCard.unlocks(.antigravity) == "Sessions, quota and setup")
    }

    /// The sidebar pulse card never points at an empty section.
    @Test func theWorkspacePulseGoesWhereThereIsSomething() {
        #expect(WorkspacePulseCard.destination(needYou: 2, projects: 0, hasSetup: false).section == .doctor)
        #expect(WorkspacePulseCard.destination(needYou: 0, projects: 3, hasSetup: true).section == .projects)
        #expect(WorkspacePulseCard.destination(needYou: 0, projects: 0, hasSetup: true).section == .inventory)
        let empty = WorkspacePulseCard.destination(needYou: 0, projects: 0, hasSetup: false)
        #expect(empty.section == .agents && empty.title == "See supported agents")
    }
}

@MainActor
@Suite(.sandboxedWrites)
struct FirstMinuteLayoutTests {
    @Test func theEmptyHomeAndTheWatchedScanRender() throws {
        let (empty, _, _) = reviewModel("empty-home")
        for phase in ScanPhase.allCases { empty.noteLandedForTesting(phase) }
        empty.lastRefresh = Date()
        let (scanning, _, _) = reviewModel("cold-scan")
        scanning.setColdStartForTesting(.newBuild)
        scanning.phases = [.quota: PhaseProgress(state: .done(0.1)), .permissions: PhaseProgress(state: .done(0.1)),
                           .sessions: PhaseProgress(state: .running, detail: "Indexing Claude sessions (16/376)…")]
        for scheme in [ColorScheme.light, .dark] {
            try renderForReview(OverviewView().environmentObject(empty).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                size: NSSize(width: 1180, height: 760), name: "experience-empty-home-\(scheme)")
            try renderForReview(OverviewView().environmentObject(scanning).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                size: NSSize(width: 1180, height: 760), name: "experience-cold-scan-\(scheme)")
        }
    }
}

// MARK: - T73 · The first viewport

/// The Overview and the Doctor on the design fixture at the main-pane sizes of a 1440 × 900 and a 1100 × 760
/// window (the sidebar's 232 pt and the toolbar taken off), so OCR word counts compare like with like.
@MainActor
@Suite(.sandboxedWrites, .serialized)
struct FirstViewportTests {
    static let sizes = [(name: "1440", size: NSSize(width: 1207, height: 848)), (name: "1100", size: NSSize(width: 867, height: 708))]

    @Test func theOverviewAndDoctorFirstViewports() throws {
        let model = designModel()
        for (name, size) in Self.sizes {
            for scheme in [ColorScheme.light, .dark] {
                try renderForReview(OverviewView().environmentObject(model).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                    size: size, name: "viewport-overview-\(name)-\(scheme)")
                try renderForReview(DoctorView().environmentObject(model).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                    size: size, name: "viewport-doctor-\(name)-\(scheme)")
            }
        }
    }

    /// Every note the Overview could print before this round is still reachable: listed in the plan, and
    /// attached by a view — body text, a hover or an ⓘ — somewhere in the source.
    @Test func everyOverviewNoteIsStillReachable() throws {
        let window = QuotaWindow(agent: .claude, label: "7-day · Fable", usedPercent: 10, resetsAt: Date().addingTimeInterval(86_400),
                                 windowSeconds: 604_800, fetchedAt: Date(), plan: nil, source: "/f", note: nil, key: "f")
        var scoped = window; scoped.scopeLabel = "Fable"
        let plan = ScreenNote.plan(for: .overview, quotaWindows: [scoped], commonDays: 30, calibration: "Calibrated.",
                                   imagesWithoutDimensions: 1, imageCount: 2, latencyFootnote: nil, spawnedRunCount: 0,
                                   skillBudgetFraction: 0.01, contextWindow: 200_000, expiredWindows: ["Old"], showsCosts: true,
                                   sessionsWithoutContext: 0)
        #expect(Set(plan.map(\.id)) == ["overview.verdictProvenance", "overview.commonWindow", "overview.toolCalibration",
                                        "overview.quotaTokenProxy", "overview.quotaExpired", "overview.imageTokens", "overview.quotaScoped"])
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var source = ""
        for file in ["Herdway/UI/Sections/OverviewView.swift", "Herdway/UI/Sections/OverviewRightNow.swift", "Herdway/UI/Components/Runway.swift"] {
            guard let text = GuardedIO.readString(root.appending(path: file), deadline: 1.0).0 else {
                print("SKIP everyOverviewNoteIsStillReachable: \(file) could not be read from the test host"); return
            }
            source += text
        }
        for name in ["verdictProvenance", "toolCalibration", "quotaTokenProxy", "quotaExpired", "imageTokens", "quotaScoped"] {
            #expect(source.contains("ScreenNote.\(name)"), "no view attaches ScreenNote.\(name)")
        }
        // The common window reaches the screen through `HistoryCoverage.windowHelp`, which begins with its words.
        #expect(source.contains("windowHelp("))
    }
}

/// The quota grid is folded on the Overview by default, so its cards are drawn here for review on their own.
@MainActor
@Suite(.sandboxedWrites)
struct QuotaGridLayoutTests {
    @Test func everyWindowCardRenders() throws {
        let model = designModel()
        let grid = BalancedGrid(minimumItemWidth: 270, spacing: Metrics.cardSpacing) {
            ForEach(model.quota.orderedWindows(at: model.quotaDisplayDate)) { QuotaWindowCard(window: $0, now: model.quotaDisplayDate) }
        }
        .padding(24)
        for scheme in [ColorScheme.light, .dark] {
            try renderForReview(grid.environmentObject(model).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                size: NSSize(width: 1207, height: 560), name: "experience-quota-grid-\(scheme)")
        }
    }
}

@Suite struct RunwayCardTests {
    /// The other windows in one line; an age is said once when it is the lead's own.
    @Test func otherWindowsAreOneLine() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        func w(_ agent: AgentKind, _ label: String, used: Double, readAgo: TimeInterval) -> QuotaReading {
            QuotaReading(window: QuotaWindow(agent: agent, label: label, usedPercent: used, resetsAt: now.addingTimeInterval(86_400),
                                             windowSeconds: 604_800, fetchedAt: now.addingTimeInterval(-readAgo), plan: nil,
                                             source: "/f", note: nil, key: label), now: now)
        }
        let lead = w(.claude, "7-day", used: 59, readAgo: 7200)
        let sameSnapshot = [lead, w(.claude, "5-hour", used: 0, readAgo: 7200), w(.codex, "Weekly", used: 41, readAgo: 60)]
        #expect(RunwayCard.others(sameSnapshot, lead: lead) == "5-hour 100% · Codex Weekly 59%")
        let fresh = w(.codex, "Weekly", used: 41, readAgo: 60)
        let mixed = [fresh, w(.claude, "7-day", used: 59, readAgo: 7200)]
        #expect(RunwayCard.others(mixed, lead: fresh).hasPrefix("Claude 7-day 41% as of "))
    }
}
