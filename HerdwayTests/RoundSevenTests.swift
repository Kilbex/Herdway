import Foundation
import SwiftUI
import AppKit
import Testing
@testable import Herdway

// Round 7 (docs/PRIORITIES-7.md): the numbers the first screen leads with, checked before the preview is
// built on top of them. T32 prices, T33 the first screen and a raw credits string, T34 disk findings ranked
// against the disk, T30 the versions the readers were verified on.

// MARK: - T32 · Price what the vendor prices, and only that

struct RoundSevenPricingTests {
    /// 504 of this Mac's Codex sessions ran on `gpt-5.6-sol`; `"gpt-5.6-sol".hasPrefix("gpt-5")` is true, and
    /// the longest-prefix rule priced them at `gpt-5`'s $1.25 / $10 — a third of the published rate.
    @Test func aNewerVersionNeverInheritsAnOlderRowsPrice() throws {
        let sol = try #require(Pricing.price(for: "gpt-5.6-sol"))
        // The list price since the promotion ended (the pricing page, read 2026-12-13).
        #expect(sol.input == 5 && sol.output == 30 && sol.cacheRead == 0.5)
        #expect(Pricing.matches("gpt-5.6-sol", prefix: "gpt-5") == false)
        #expect(Pricing.matches("gpt-5.5", prefix: "gpt-5") == false)
        // The old rule, re-applied beside the new one: this is the line that was wrong.
        #expect("gpt-5.6-sol".hasPrefix("gpt-5"))
        let five = try #require(Pricing.price(for: "gpt-5"))
        #expect(five.input == 1.25)
        #expect(Pricing.price(for: "gpt-5")?.input != Pricing.price(for: "gpt-5.6-sol")?.input)
    }

    @Test func datedSuffixesStillMatchTheirRow() throws {
        let opus = try #require(Pricing.price(for: "claude-opus-4-5-20251001"))
        #expect(opus.input == 5)
        #expect(Pricing.matches("claude-opus-4-5-20251001", prefix: "claude-opus-4-5"))
        #expect(Pricing.price(for: "claude-opus-5[1m]")?.input == 5)
        // A provider prefix, as OpenCode writes it.
        #expect(Pricing.price(for: "openai/gpt-5.6-sol")?.output == 30)
        #expect(Pricing.price(for: "gpt-5-codex")?.input == 1.25)
    }

    @Test func modelsTheVendorDoesNotSellStayUnpriced() {
        #expect(Pricing.price(for: "gpt-5.3-codex-spark") == nil)
        #expect(Pricing.price(for: "codex-auto-review") == nil)
        // Its parent row is still there for the model that is actually sold.
        #expect(Pricing.price(for: "gpt-5.3-codex")?.input == 1.75)
        #expect(Pricing.price(for: "gpt-6-astra")?.output == 50)
        #expect(Pricing.price(for: "gpt-5.6-terra")?.input == 2)
        #expect(Pricing.price(for: "gpt-5.6-luna")?.input == 0.2)
        #expect(Pricing.price(for: "gpt-5.5")?.input == 5)
        #expect(Pricing.price(for: "gpt-5.5-pro")?.output == 180)
    }

    /// The arithmetic of §2's reference script, on one session's worth of `gpt-5.6-sol` tokens.
    @Test func solSessionCostsWhatThePageSays() throws {
        let c = try #require(Pricing.cost(model: "gpt-5.6-sol", input: 1_000_000, output: 100_000, cacheRead: 10_000_000, cacheWrite5m: 0, cacheWrite1h: 0))
        #expect(abs(c - (5 + 3 + 5)) < 1e-9)
    }

    /// The cache header is written by hand, so a field added to `SessionIndex` is not in the file until it is
    /// added there too. The first round-7 build stamped the version on the index and never wrote it: every
    /// launch read 0, re-indexed for 56 s, and wrote 0 again.
    @Test func cacheHeaderCarriesThePriceTableVersion() throws {
        var idx = SessionIndex()
        idx.priceTableVersion = Pricing.tableVersion
        let bytes = try #require(SessionIndexer.encodeCache(idx))
        let back = try JSONDecoder().decode(SessionIndex.self, from: bytes)
        #expect(back.priceTableVersion == Pricing.tableVersion)
        // An older cache with no such key still decodes, and reads as unpriced-by-this-table.
        let old = try JSONDecoder().decode(SessionIndex.self, from: Data("{\"sessions\":[],\"requestedHistoryDays\":30}".utf8))
        #expect(old.priceTableVersion == 0)
        #expect(old.requestedHistoryDays == 30)
    }

    @Test func theTileNamesTheUnpricedModelsNotOnlyTheirCount() {
        var totals = ComparableTotals()
        #expect(totals.unpricedText == nil)
        totals.unpriced = 91
        totals.unpricedModels = ["gpt-6-astra": 76, "codex-auto-review": 14, "x": 1]
        #expect(totals.unpricedText == "76 on gpt-6-astra, 14 on codex-auto-review, 1 on x unpriced")
        totals.unpricedModels["y"] = 2
        #expect(totals.unpricedText == "76 on gpt-6-astra, 14 on codex-auto-review, 2 on y, 1 more unpriced")
    }
}

// MARK: - T33 · A raw vendor string on the first screen

struct RoundSevenCreditsTests {
    private func window(balance: String?, unlimited: Bool? = nil) -> QuotaWindow {
        QuotaWindow(agent: .codex, label: "Weekly", usedPercent: 50, resetsAt: nil, windowSeconds: nil, fetchedAt: nil,
                    plan: "pro", source: "fixture", note: nil, creditsBalance: balance, creditsUnlimited: unlimited)
    }

    @Test func creditsBalanceIsANumberNotTheVendorsString() {
        #expect(window(balance: "490.0697390000").creditsText == "Credits balance 490.07")
        #expect(window(balance: "0.5").creditsText == "Credits balance 0.5")
        #expect(window(balance: "12").creditsText == "Credits balance 12")
        #expect(window(balance: "0").creditsText == nil)
        #expect(window(balance: "0.0000").creditsText == nil)
        #expect(window(balance: nil).creditsText == nil)
        #expect(window(balance: "490.07", unlimited: true).creditsText == nil)
        // A string Herdway cannot parse is still the vendor's balance, so it is shown as written.
        #expect(window(balance: "n/a").creditsText == "Credits balance n/a")
    }
}

// MARK: - T34 · Disk findings are ranked against the disk

@Suite(.sandboxedWrites)
struct RoundSevenDiskTests {
    @Test func severityIsTakenAgainstFreeSpace() {
        let log: Int64 = 653_377_536
        #expect(DiskAudit.severity(reclaimable: log, free: 244_000_000_000) == .medium)
        #expect(DiskAudit.severity(reclaimable: log, free: 8_000_000_000) == .high)
        #expect(DiskAudit.severity(reclaimable: 15_000_000_000, free: 244_000_000_000) == .high)
        #expect(DiskAudit.severity(reclaimable: log, free: nil) == .medium)
        #expect(DiskAudit.severity(reclaimable: log, free: -1) == .medium)
        #expect(DiskAudit.severity(reclaimable: log, free: 0) == .high)
        // Exactly 5 % is High; just under is not.
        #expect(DiskAudit.severity(reclaimable: 5_000_000_000, free: 100_000_000_000) == .high)
        #expect(DiskAudit.severity(reclaimable: 4_999_999_999, free: 100_000_000_000) == .medium)
    }

    private func report(free: Int64?) -> DiskReport {
        var report = DiskReport()
        report.freeBytes = free
        report.entries = [DiskEntry(agent: .codex, path: "/fixture/.codex/logs_2.sqlite", bytes: 653_377_536, files: 1,
                                    truncated: false, category: "Logs", reclaimable: true, note: nil)]
        return report
    }

    @Test func theDebugLogFindingCarriesTheDiskItSitsOn() async throws {
        let roomy = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: [:], bench: [:],
                                                  disk: report(free: 244_000_000_000), environment: [:])
        let finding = try #require(roomy.first { $0.id == "disk.codex.logs.logs_2.sqlite" })
        #expect(finding.severity == .medium)
        #expect(finding.detail.contains("free"))
        #expect(finding.detail.contains("244"))
        #expect(finding.fixes.contains { if case .trash = $0.kind { return true } else { return false } })

        let tight = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: [:], bench: [:],
                                                  disk: report(free: 8_000_000_000), environment: [:])
        #expect(tight.first { $0.id == "disk.codex.logs.logs_2.sqlite" }?.severity == .high)

        let full = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: [:], bench: [:],
                                                 disk: report(free: 0), environment: [:])
        #expect(full.first { $0.id == "disk.codex.logs.logs_2.sqlite" }?.severity == .high)
    }
}

// MARK: - T30 · Which build the numbers were checked on

@Suite(.sandboxedWrites)
struct RoundSevenVerifiedVersionTests {
    @Test func versionsCompareNumerically() {
        #expect(VerifiedVersions.isNewer("2.1.263", than: "2.1.257"))
        #expect(!VerifiedVersions.isNewer("2.1.257", than: "2.1.257"))
        #expect(!VerifiedVersions.isNewer("2.1.9", than: "2.1.257"))
        #expect(VerifiedVersions.isNewer("0.154.0-alpha.6.2", than: "0.148.0"))
        #expect(!VerifiedVersions.isNewer("0.154.0-alpha.6.2", than: "0.154.0"))
        #expect(VerifiedVersions.isNewer("0.154.0", than: "0.154.0-alpha.6.2"))
        #expect(VerifiedVersions.isNewer("codex-cli 0.153.4", than: "0.148.0"))
        #expect(VerifiedVersions.isNewer("2.1.263 (Claude Code)", than: "v2.1.257"))
        // A string with no version in it never raises a finding by accident.
        #expect(!VerifiedVersions.isNewer("installed", than: "0.148.0"))
        #expect(!VerifiedVersions.isNewer("0.148.0", than: "installed"))
    }

    private func status(_ kind: AgentKind, version: String?) -> AgentStatus {
        AgentStatus(kind: kind, homeExists: true, cliPath: "/usr/local/bin/\(kind.rawValue)", version: version,
                    homePath: "/fixture", dataSizeBytes: 0, lastActivity: nil)
    }

    private func session(_ agent: AgentKind, version: String?, at: Date) -> SessionRecord {
        SessionRecord(agent: agent, sessionId: UUID().uuidString, projectPath: "/p", title: "t", firstPrompt: "",
                      startedAt: at, endedAt: at, models: [], usage: TokenUsage(input: 10),
                      costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                      skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                      lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t", transcriptBytes: 0,
                      cliVersion: version, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
    }

    @Test func aNewerBuildOnPathOrInTheRecordsRaisesAnAwarenessFinding() throws {
        let verified = try #require(VerifiedVersions.entry(for: .codex))
        // Same build everywhere: nothing to say.
        let quiet = VerifiedVersions.findings(agents: [status(.codex, version: verified.version)],
                                              sessions: [session(.codex, version: verified.version, at: Date())])
        #expect(quiet.isEmpty)

        // Newer thread recorded by a pre-release build ahead of the verified baseline.
        let t0 = Date(timeIntervalSince1970: 1_789_000_000)
        let findings = VerifiedVersions.findings(
            agents: [status(.codex, version: verified.version)],
            sessions: [session(.codex, version: "0.140.0", at: t0.addingTimeInterval(-86_400)),
                       session(.codex, version: "0.178.0-alpha.6.2", at: t0)])
        let finding = try #require(findings.first)
        #expect(finding.id == "version.unverified.codex")
        #expect(finding.severity == .info)
        #expect(finding.disposition == .information)
        #expect(finding.limitation == .vendorFormat)
        #expect(finding.fixes.isEmpty)
        #expect(finding.detail.contains("0.178.0-alpha.6.2"))
        #expect(finding.detail.contains(verified.version))
        #expect(!finding.detail.contains("build on PATH"))

        let onPath = VerifiedVersions.findings(agents: [status(.codex, version: "0.180.0")], sessions: [])
        #expect(onPath.first?.detail.contains("The build on PATH is 0.180.0") == true)

        let pathOnly = AgentStatus(kind: .codex, homeExists: false, cliPath: "/usr/local/bin/codex",
                                   version: "0.180.0", homePath: "/fixture/.codex",
                                   dataSizeBytes: 0, lastActivity: nil)
        #expect(VerifiedVersions.findings(agents: [pathOnly], sessions: []).isEmpty)
    }

    @Test func anOlderSessionDoesNotOutrankTheNewestOne() {
        let t0 = Date(timeIntervalSince1970: 1_789_000_000)
        let newest = VerifiedVersions.newestRecordedVersion(for: .claude, in: [
            session(.claude, version: "2.1.263", at: t0.addingTimeInterval(-3600)),
            session(.claude, version: "2.1.257", at: t0),
            session(.codex, version: "9.9.9", at: t0.addingTimeInterval(3600)),
        ])
        #expect(newest?.version == "2.1.257")
    }
}

// MARK: - T29 · See the change, then make it

@Suite(.sandboxedWrites)
struct RoundSevenPreviewTests {
    private func dir(_ name: String) -> URL { TestSandbox.tempDirectory(name) }

    @Test func writeFilePreviewIncludesTheWholeOriginal() throws {
        let file = dir("preview-large-file").appending(path: "AGENTS.md")
        let original = String(repeating: "a", count: 8_000_000) + "\nDo not lose this tail.\n"
        try Data(original.utf8).write(to: file)
        let plan = try FixPlanner.plan(FixAction(label: "Replace", kind: .writeFile(path: file.path, contents: "new\n")), finding: nil)
        #expect(plan.files.first?.before?.utf8.count == original.utf8.count)
        #expect(plan.files.first?.before?.hasSuffix("\nDo not lose this tail.\n") == true)
        #expect(plan.files.first?.shaBefore == FS.sha256(Data(original.utf8)))
    }

    @Test func writeFilePreviewRefusesUnreadableOrNonUTF8Originals() throws {
        let directory = dir("preview-unreadable")
        let invalid = directory.appending(path: "invalid.md")
        try Data([0xFF, 0xFE, 0x61]).write(to: invalid)
        for file in [directory, invalid] {
            #expect(throws: FixExecutor.FixError.self) {
                try FixPlanner.plan(FixAction(label: "Replace", kind: .writeFile(path: file.path, contents: "new\n")), finding: nil)
            }
        }
    }

    @Test func aNewFileThatCannotBeHashedDoesNotMatchAnAbsentPreview() async throws {
        let file = dir("preview-unreadable-commit").appending(path: "AGENTS.md")
        let plan = try FixPlanner.plan(FixAction(label: "Create", kind: .writeFile(path: file.path, contents: "new\n")), finding: nil)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await #expect(throws: FixPlanner.Stale.self) { try await FixPlanner.commit(plan) }
        #expect(FS.isDirectory(file))
    }

    @Test func trashCommitSkipsFilesThatWereAbsentFromThePreview() async throws {
        let file = dir("preview-new-trash-file").appending(path: "new.log")
        let plan = try FixPlanner.plan(FixAction(label: "Trash", kind: .trash(path: file.path)), finding: nil)
        #expect(plan.changesNothing)
        try Data("created after preview".utf8).write(to: file)
        let recorder = WriteRecorder()
        defer {
            // Clean up this fixture even when checking the original, buggy implementation.
            for write in recorder.recorded {
                if let path = write.trashPath { try? FileManager.default.removeItem(atPath: path) }
            }
        }
        try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
        #expect(FS.exists(file))
        #expect(recorder.recorded.isEmpty)
    }

    /// The file on this Mac, shape for shape: four keys, not alphabetical.
    private let settings = """
    {
      "model": "opus",
      "effortLevel": "xhigh",
      "modelSettings": {
        "opus": { "thinking": "adaptive" }
      },
      "skipDangerousModePermissionPrompt": true
    }

    """

    @Test func aOneKeyChangeIsAOneLineDiffAndKeepsTheFilesOrder() throws {
        let d = dir("preview-json")
        let file = d.appending(path: "settings.json").path
        try Data(settings.utf8).write(to: URL(fileURLWithPath: file))
        let fix = FixAction(label: "Set effort", kind: .claudeSetting(file: file, key: "effortLevel", jsonValue: "\"max\""))
        let plan = try FixPlanner.plan(fix, finding: nil)
        let change = try #require(plan.files.first)
        #expect(plan.files.count == 1)
        #expect(change.path == file)
        #expect(!change.creates)
        let diff = change.diff
        #expect(diff.added == 1 && diff.removed == 1)
        #expect(diff.hunks.count == 1)
        #expect(diff.hunks[0].lines.contains { $0.op == .remove && $0.text.contains("\"xhigh\"") })
        #expect(diff.hunks[0].lines.contains { $0.op == .add && $0.text.contains("\"max\"") })
        // Order preserved: the same keys in the same order, one value different.
        let keysBefore = OrderedJSON.keyOrder(in: settings)[""]
        let keysAfter = OrderedJSON.keyOrder(in: change.after)[""]
        #expect(keysAfter == keysBefore)
        #expect(keysAfter == ["model", "effortLevel", "modelSettings", "skipDangerousModePermissionPrompt"])
        // The old writer, re-applied beside the new one: sorted keys moved every line.
        let obj = try #require(JSONC.parse(Data(settings.utf8)) as? [String: Any])
        let sorted = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        #expect(OrderedJSON.keyOrder(in: String(decoding: sorted, as: UTF8.self))[""] != keysBefore)

        // A new key lands at the end, as one added line.
        let added = try FixPlanner.plan(FixAction(label: "Raise", kind: .claudeSetting(file: file, key: "skillListingBudgetFraction", jsonValue: "0.02")), finding: nil)
        let addedDiff = try #require(added.files.first).diff
        #expect(addedDiff.added == 1 && addedDiff.removed == 0 || (addedDiff.added == 2 && addedDiff.removed == 1))
        #expect(try #require(added.files.first).after.hasSuffix("\"skillListingBudgetFraction\": 0.02\n}\n"))
    }

    @Test func nothingIsWrittenUntilCommitAndCommitWritesExactlyThePreview() async throws {
        let d = dir("preview-commit")
        let file = d.appending(path: "settings.json").path
        try Data(settings.utf8).write(to: URL(fileURLWithPath: file))
        let plan = try FixPlanner.plan(FixAction(label: "Set effort", kind: .claudeSetting(file: file, key: "effortLevel", jsonValue: "\"max\"")), finding: nil)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == settings)
        let recorder = WriteRecorder()
        try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
        #expect(try String(contentsOfFile: file, encoding: .utf8) == plan.files[0].after)
        // The journal saw the write, with a backup that holds the original bytes — what Undo restores.
        let write = try #require(recorder.recorded.first)
        #expect(write.change == .replaced)
        let backup = try #require(write.backupPath)
        #expect(try String(contentsOfFile: backup, encoding: .utf8) == settings)
        #expect(JSONC.object(at: URL(fileURLWithPath: file))?["effortLevel"] as? String == "max")
    }

    @Test func aFileEditedAfterThePreviewIsRefusedWhole() async throws {
        let d = dir("preview-stale")
        let file = d.appending(path: "settings.json").path
        try Data(settings.utf8).write(to: URL(fileURLWithPath: file))
        let plan = try FixPlanner.plan(FixAction(label: "Set effort", kind: .claudeSetting(file: file, key: "effortLevel", jsonValue: "\"max\"")), finding: nil)
        let edited = settings.replacingOccurrences(of: "\"opus\"", with: "\"sonnet\"")
        try Data(edited.utf8).write(to: URL(fileURLWithPath: file))
        await #expect(throws: FixPlanner.Stale.self) { try await FixPlanner.commit(plan) }
        #expect(try String(contentsOfFile: file, encoding: .utf8) == edited)
        // A fresh plan is made from the file as it is now, and carries the edit.
        let fresh = try FixPlanner.plan(plan.fix, finding: nil)
        #expect(fresh.files[0].after.contains("\"sonnet\""))
        #expect(fresh.files[0].after.contains("\"max\""))
    }

    @Test func codexTOMLPlansShowTheLineAndValidateBeforeWriting() async throws {
        let d = dir("preview-toml")
        let path = d.appending(path: "config.toml").path
        let text = "model = \"gpt-5.6-sol\"\n\n[mcp_servers.docs]\ncommand = \"npx\"\nargs = [\"docs-mcp\"]\n\n[mcp_servers.repl]\ncommand = \"node\"\n"
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        try await CodexConfigEditor.$scopedConfigPath.withValue(path) {
            let plan = try FixPlanner.plan(FixAction(label: "Disable docs", kind: .codexMCPEnabled(name: "docs", enabled: false)), finding: nil)
            let change = try #require(plan.files.first)
            #expect(change.validation == .toml)
            #expect(change.diff.added == 1 && change.diff.removed == 0)
            #expect(change.diff.hunks[0].lines.contains { $0.op == .add && $0.text == "enabled = false" })
            #expect(change.after.contains("[mcp_servers.repl]\ncommand = \"node\"\n"))
            #expect(plan.effect.contains("does not repair"))
            #expect(plan.recovery == .undo)
            try await FixPlanner.commit(plan)
        }
        let doc = TOMLParser.parse(try String(contentsOfFile: path, encoding: .utf8))
        #expect(doc.error == nil)
        #expect(doc.value(at: ["mcp_servers", "docs", "enabled"])?.bool == false)
        #expect(doc.value(at: ["mcp_servers", "repl", "command"])?.string == "node")
    }

    @Test func trashAndProcessPlansSayWhatTheyWouldTouchAndHowItComesBack() throws {
        let d = dir("preview-trash")
        let big = d.appending(path: "logs_2.sqlite")
        try Data(repeating: 0, count: 4096).write(to: big)
        let plan = try FixPlanner.plan(FixAction(label: "Move to Trash", kind: .trashMany(paths: [big.path, d.appending(path: "gone").path]), destructive: true), finding: nil)
        #expect(plan.trash.count == 2)
        #expect(plan.trash[0].bytes == 4096 && plan.trash[0].exists)
        #expect(!plan.trash[1].exists)
        #expect(plan.trashBytes == 4096)
        #expect(plan.recovery == .finder)
        #expect(!plan.changesNothing)

        let stop = try FixPlanner.plan(FixAction(label: "Quit", kind: .terminateProcess(pid: 1, command: "launchd"), destructive: true), finding: nil)
        #expect(stop.processes.count == 1)
        if case .none(let why) = stop.recovery { #expect(why.contains("Cannot be undone")) } else { Issue.record("a process stop must say it cannot be undone") }
        #expect(stop.effect.contains("SIGTERM"))

        let nothing = try FixPlanner.plan(FixAction(label: "Quit", kind: .terminateProcess(pid: 2_000_000, command: "ghost"), destructive: true), finding: nil)
        #expect(nothing.changesNothing)
    }

    @Test func orderedJSONRoundTripsAndKeepsNestedOrder() throws {
        let text = "{\"z\": 1, \"a\": {\"y\": [ {\"k\": 2, \"b\": 3} ], \"x\": \"s/l\\\\ash\"}, \"m\": null, \"t\": true, \"f\": 1.5}\n"
        var obj = try #require(JSONC.parse(Data(text.utf8)) as? [String: Any])
        obj["new"] = "v"
        let out = OrderedJSON.render(obj, like: text)
        #expect(OrderedJSON.keyOrder(in: out)[""] == ["z", "a", "m", "t", "f", "new"])
        #expect(OrderedJSON.keyOrder(in: out)["a"] == ["y", "x"])
        #expect(OrderedJSON.keyOrder(in: out)["a/y/*"] == ["k", "b"])
        #expect(out.contains("\"x\": \"s/l\\\\ash\""))
        #expect(out.contains("\"m\": null") && out.contains("\"t\": true") && out.contains("\"f\": 1.5"))
        let back = try #require(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
        #expect(NSDictionary(dictionary: back) == NSDictionary(dictionary: obj))
        #expect(out.hasSuffix("}\n"))
        #expect(OrderedJSON.render([:], like: nil) == "{}\n")
    }

    @Test func lineDiffKeepsContextAndElidesTheRest() {
        let old = (1...20).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let new = old.replacingOccurrences(of: "line 5\n", with: "line five\n").replacingOccurrences(of: "line 17\n", with: "")
        let diff = LineDiff.between(old, new)
        #expect(diff.added == 1 && diff.removed == 2)
        #expect(diff.hunks.count == 2)
        #expect(diff.hunks[0].lines.map(\.op) == [.same, .same, .remove, .add, .same, .same])
        #expect(diff.hunks[1].lines.contains { $0.op == .remove && $0.text == "line 17" })
        #expect(LineDiff.between("a\nb\n", "a\nb\n").isEmpty)
        #expect(LineDiff.between("", "x\n").added == 1)
    }

    /// The un-previewed path and the previewed one are one path: `FixExecutor.apply` without a plan makes
    /// and commits the same plan the sheet would have shown.
    @Test @MainActor func applyingWithoutAPreviewWritesWhatThePreviewWouldHaveShown() async throws {
        let d = dir("preview-apply")
        let file = d.appending(path: "settings.json").path
        try Data(settings.utf8).write(to: URL(fileURLWithPath: file))
        let fix = FixAction(label: "Set effort", kind: .claudeSetting(file: file, key: "effortLevel", jsonValue: "\"max\""))
        let expected = try FixPlanner.plan(fix, finding: nil).files[0].after
        let writes = try await FixExecutor.apply(fix, model: AppModel())
        #expect(writes.count == 1)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == expected)
    }
}

// MARK: - T29 · The sheet, drawn

/// Native layout of the preview at the size the plan's acceptance names, both appearances, with a fixture
/// for each shape: a JSON edit with a finding, a TOML edit, a Trash move. Captures land in
/// `HERDWAY_UI_REVIEW_DIR` when set; the layout assertions run regardless.
@Suite(.sandboxedWrites)
@MainActor
struct RoundSevenPreviewLayoutTests {
    @Test func previewSheetLaysOutAtItsAcceptanceSize() throws {
        let model = AppModel()
        let settings = "{\n  \"model\": \"opus\",\n  \"effortLevel\": \"xhigh\",\n  \"skipDangerousModePermissionPrompt\": true\n}\n"
        let finding = DoctorFinding(id: "culled-fixture", severity: .high, category: .context, agent: .claude,
                                    title: "3 skill descriptions are silently dropped",
                                    detail: "Fixture.", evidence: [], paths: [], fixes: [], reclaimBytes: nil)
        let json = FixPlan(fix: FixAction(label: "Raise budget to 2 %", kind: .claudeSetting(file: "/Users/me/.claude/settings.json", key: "skillListingBudgetFraction", jsonValue: "0.02")),
                           finding: finding,
                           files: [FixPlan.FileChange(path: "/Users/me/.claude/settings.json", before: settings,
                                                      after: settings.replacingOccurrences(of: "true\n}", with: "true,\n  \"skillListingBudgetFraction\": 0.02\n}"),
                                                      shaBefore: "x", validation: .json)],
                           effect: FixPlanner.effect(for: .claudeSetting(file: "", key: "skillListingBudgetFraction", jsonValue: "0.02")),
                           recovery: .undo)
        let toml = "[mcp_servers.docs]\ncommand = \"npx\"\n\n[mcp_servers.repl]\ncommand = \"node\"\n"
        let codex = FixPlan(fix: FixAction(label: "Disable docs for Codex", kind: .codexMCPEnabled(name: "docs", enabled: false)),
                            finding: nil,
                            files: [FixPlan.FileChange(path: "/Users/me/.codex/config.toml", before: toml,
                                                       after: toml.replacingOccurrences(of: "command = \"npx\"\n", with: "command = \"npx\"\nenabled = false\n"),
                                                       shaBefore: "x", validation: .toml)],
                            effect: FixPlanner.effect(for: .codexMCPEnabled(name: "docs", enabled: false)), recovery: .undo)
        let trash = FixPlan(fix: FixAction(label: "Move to Trash", kind: .trash(path: "/Users/me/.codex/logs_2.sqlite"), destructive: true),
                            finding: nil,
                            trash: [FixPlan.TrashItem(path: "/Users/me/.codex/logs_2.sqlite", bytes: 653_377_536, isDirectory: false, exists: true)],
                            effect: FixPlanner.effect(for: .trash(path: "")), recovery: .finder)
        for scheme in [ColorScheme.light, .dark] {
            for (name, plan) in [("json", json), ("toml", codex), ("trash", trash)] {
                try checkLayout(ChangePreviewSheet(plan: plan).environmentObject(model).preferredColorScheme(scheme),
                                name: "preview-\(name)-\(scheme)", sizes: [NSSize(width: 660, height: 560)])
            }
        }
    }

    private func checkLayout<V: View>(_ root: V, name: String, sizes: [NSSize]) throws {
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: sizes[0]), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for size in sizes {
            window.setContentSize(size)
            for _ in 0..<3 {
                host.needsLayout = true
                window.contentView?.layoutSubtreeIfNeeded()
                window.updateConstraintsIfNeeded()
            }
            #expect(host.frame.width.isFinite && host.frame.height.isFinite)
            #expect(abs(host.frame.width - size.width) < 1)
            if let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
                let folder = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let png = try #require(Snapshotter.capture(window))
                try png.write(to: folder.appending(path: "\(name).png"))
            }
        }
    }
}

// MARK: - T29 · The splice: only the member that changes moves

struct RoundSevenSpliceTests {
    private func parsed(_ s: String) -> NSDictionary { NSDictionary(dictionary: (JSONC.parse(Data(s.utf8)) as? [String: Any]) ?? [:]) }

    @Test func settingAKeyLeavesEveryOtherByteAlone() throws {
        let text = "{\n    \"model\": \"opus\",\n    \"nested\": { \"a\": 1, \"b\": [1, 2] },\n    \"flag\": true\n}\n"
        let out = try #require(JSONSplice.apply([.set(path: ["model"], value: "sonnet")], to: text))
        #expect(out == text.replacingOccurrences(of: "\"opus\"", with: "\"sonnet\""))
        // Four-space indentation is the file's, and a new key takes it.
        let added = try #require(JSONSplice.apply([.set(path: ["new"], value: 0.02)], to: text))
        #expect(added == "{\n    \"model\": \"opus\",\n    \"nested\": { \"a\": 1, \"b\": [1, 2] },\n    \"flag\": true,\n    \"new\": 0.02\n}\n")
        // Into an inline object, inline.
        let nested = try #require(JSONSplice.apply([.set(path: ["nested", "c"], value: "x")], to: text))
        #expect(nested.contains("{ \"a\": 1, \"b\": [1, 2], \"c\": \"x\" }"))
        let inlineSet = try #require(JSONSplice.apply([.set(path: ["nested", "a"], value: 9)], to: text))
        #expect(inlineSet.contains("{ \"a\": 9, \"b\": [1, 2] }"))
    }

    @Test func removingAMemberTakesItsSeparatorWithIt() throws {
        let text = "{\n  \"a\": 1,\n  \"b\": 2,\n  \"c\": 3\n}\n"
        #expect(try #require(JSONSplice.apply([.remove(path: ["a"])], to: text)) == "{\n  \"b\": 2,\n  \"c\": 3\n}\n")
        #expect(try #require(JSONSplice.apply([.remove(path: ["b"])], to: text)) == "{\n  \"a\": 1,\n  \"c\": 3\n}\n")
        #expect(try #require(JSONSplice.apply([.remove(path: ["c"])], to: text)) == "{\n  \"a\": 1,\n  \"b\": 2\n}\n")
        #expect(try #require(JSONSplice.apply([.remove(path: ["zz"])], to: text)) == text)
        let one = "{\n  \"skillOverrides\": {\n    \"x\": \"off\"\n  }\n}\n"
        #expect(try #require(JSONSplice.apply([.remove(path: ["skillOverrides", "x"])], to: one)) == "{\n  \"skillOverrides\": {}\n}\n")
        #expect(try #require(JSONSplice.apply([.remove(path: ["skillOverrides"])], to: one)) == "{}\n")
    }

    @Test func arraysGainAndLoseOneElementAtATime() throws {
        let text = "{\n  \"disabledMcpServers\": [\n    \"alpha\",\n    \"beta\"\n  ],\n  \"k\": 1\n}\n"
        let appended = try #require(JSONSplice.apply([.append(path: ["disabledMcpServers"], value: "gamma")], to: text))
        #expect(appended == "{\n  \"disabledMcpServers\": [\n    \"alpha\",\n    \"beta\",\n    \"gamma\"\n  ],\n  \"k\": 1\n}\n")
        #expect(LineDiff.between(text, appended).added == 2 && LineDiff.between(text, appended).removed == 1)
        let removed = try #require(JSONSplice.apply([.removeElement(path: ["disabledMcpServers"], value: "alpha")], to: text))
        #expect(removed == "{\n  \"disabledMcpServers\": [\n    \"beta\"\n  ],\n  \"k\": 1\n}\n")
        // Creating the array when the key is absent.
        let created = try #require(JSONSplice.apply([.append(path: ["list"], value: "v")], to: "{\n  \"k\": 1\n}\n"))
        #expect(parsed(created) == ["k": 1, "list": ["v"]] as NSDictionary)
        // Creating a missing parent object.
        let deep = try #require(JSONSplice.apply([.set(path: ["enabledPlugins", "p@m"], value: false)], to: "{\n  \"k\": 1\n}\n"))
        #expect(parsed(deep) == ["k": 1, "enabledPlugins": ["p@m": false]] as NSDictionary)
        #expect(deep == "{\n  \"k\": 1,\n  \"enabledPlugins\": {\n    \"p@m\": false\n  }\n}\n")
    }

    @Test func aFileTheSpliceCannotPlaceFallsBackToAFullRender() throws {
        // Unbalanced text cannot be tokenised; the editor then renders the whole object, which is still correct.
        #expect(JSONSplice.apply([.set(path: ["a"], value: 1)], to: "{ \"a\": ") == nil)
        let d = TestSandbox.tempDirectory("splice-fallback")
        let file = d.appending(path: "settings.json").path
        try Data("{\"a\":1,\"b\":{\"c\":2}}".utf8).write(to: URL(fileURLWithPath: file))
        let planned = try #require(try ClaudeSettingsEditor.planSet(file: file, key: "b", jsonValue: "3").first)
        #expect(parsed(planned.renderedText) == ["a": 1, "b": 3] as NSDictionary)
    }
}

// MARK: - T35 · Fold empty sessions

/// 21 of this Mac's 1,015 top-level records are runs the agent opened and never used: no model, no tokens,
/// no turn, drawn as "(untitled) · 8 ms · $0". They are folded out of the table and counted in the coverage
/// strip, where one click brings them back — hidden, never dropped.
///
/// The fixtures below are the shapes this Mac's cache actually holds on 2026-09-14: 21 fully-read Claude
/// records with nothing in them, and four Codex rollouts that look identical *because Herdway read them from
/// the tail only* and whose transcripts are 18–48 KB. The second kind is the one a count must not swallow.
@MainActor
struct RoundSevenEmptyRunTests {

    private func run(_ id: String, agent: AgentKind = .claude, tokens: Int = 0, turns: Int = 0,
                     models: [String] = [], fullyParsed: Bool = true, title: String = "",
                     project: String = "/p", prompt: String = "", children: Int = 0,
                     tools: [String: Int] = [:]) -> SessionRecord {
        var r = SessionRecord(agent: agent, sessionId: id, projectPath: project, title: title,
                              firstPrompt: prompt, startedAt: Date(timeIntervalSince1970: 1_780_000_000),
                              endedAt: Date(timeIntervalSince1970: 1_780_000_000.008), models: models,
                              usage: TokenUsage(input: tokens), costEstimate: nil, turns: turns,
                              userMessages: 0, toolCalls: tools, toolResultChars: [:], skillsInvoked: [:],
                              agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                              lastContextTokens: nil, contextWindow: nil,
                              transcriptPath: "/t/\(id).jsonl", transcriptBytes: 3_000, cliVersion: nil,
                              gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
        r.transcriptFullyParsed = fullyParsed
        r.childCount = children
        if children > 0 { r.childUsage = TokenUsage(input: 1_200_000) }
        return r
    }

    private let byDate = [KeyPathComparator(\SessionRecord.startedAt, order: .reverse)]

    /// The four Codex rollouts. `transcriptFullyParsed` is what separates them from the 21, and it is the
    /// distinction `SessionRecord` already states: a record Herdway did not read is not a record the agent
    /// left empty, and no count may treat the two alike.
    @Test func aTranscriptReadFromTheTailIsNeverCalledEmpty() {
        #expect(run("blank").isEmptyRun)
        var tail = run("rollout", agent: .codex, fullyParsed: false, title: "Realtime Voice Chat")
        tail.transcriptBytes = 47_726
        #expect(tail.isEmptyRun == false)
        // Every other field is identical: the flag is the whole difference.
        #expect(tail.models.isEmpty && tail.usage == TokenUsage() && tail.turns == 0)
    }

    /// A record whose own usage is zero but which spawned runs that did the work. The table shows such a row
    /// as its whole subtree (`⊕`), so 1.2M tokens may not be folded away as "empty".
    @Test func aRunThatSpawnedWorkIsNotEmpty() {
        let parent = run("parent", children: 3)
        #expect(parent.usage == TokenUsage() && parent.turns == 0)
        #expect(parent.usageWithChildren.total == 1_200_000)
        #expect(parent.isEmptyRun == false)
        // And one that only called a tool.
        #expect(run("tooled", tools: ["Bash": 1]).isEmptyRun == false)
        // A single token, a single turn or a named model is enough to be a session.
        #expect(run("tokens", tokens: 1).isEmptyRun == false)
        #expect(run("turn", turns: 1).isEmptyRun == false)
        #expect(run("model", models: ["claude-opus-5"]).isEmptyRun == false)
    }

    /// The fold: the rows lose exactly the empty runs, and the count of what went is carried out with them.
    @Test func theFoldRemovesTheEmptyRunsAndCarriesTheCountOut() {
        let records = [run("real", tokens: 500, turns: 4, models: ["claude-opus-5"], title: "Real"),
                       run("blank-1"), run("blank-2"),
                       run("tail", agent: .codex, fullyParsed: false, title: "Read from the tail")]
        let folded = SessionsView.rowSet(records, search: "", agent: nil, hideChildRuns: true,
                                         showEmpty: false, sortOrder: byDate)
        #expect(folded.rows.map(\.sessionId) == ["real", "tail"])
        #expect(folded.folded == 2)
        // Shown: the same rows the table had before this task, and the count is still printed.
        let shown = SessionsView.rowSet(records, search: "", agent: nil, hideChildRuns: true,
                                        showEmpty: true, sortOrder: byDate)
        #expect(shown.rows.count == 4)
        #expect(shown.folded == 2)
        // `rows` still answers what it always did.
        #expect(SessionsView.rows(records, search: "", agent: nil, hideChildRuns: true, sortOrder: byDate).count == 4)
    }

    /// The number in the strip is over the records that pass every *other* filter, so narrowing the table
    /// narrows it too. A count that ignored the agent filter would claim 21 hidden rows on a screen showing
    /// only Codex, where none of them are.
    @Test func theCountFollowsEveryOtherFilter() {
        let records = [run("c-real", agent: .claude, tokens: 5, turns: 1, models: ["m"], title: "Alpha"),
                       run("c-blank", agent: .claude, title: "Alpha leftovers"),
                       run("x-blank", agent: .codex, title: "Beta leftovers"),
                       run("kid-blank", agent: .claude, title: "spawned leftovers")]
        var kid = records[3]; kid.parentSessionId = "c-real"
        let all = [records[0], records[1], records[2], kid]

        #expect(SessionsView.rowSet(all, search: "", agent: nil, hideChildRuns: true, showEmpty: false, sortOrder: byDate).folded == 2)
        #expect(SessionsView.rowSet(all, search: "", agent: .codex, hideChildRuns: true, showEmpty: false, sortOrder: byDate).folded == 1)
        #expect(SessionsView.rowSet(all, search: "", agent: .claude, hideChildRuns: true, showEmpty: false, sortOrder: byDate).folded == 1)
        // Spawned runs shown: the empty child is inside the filter, so it is inside the count.
        #expect(SessionsView.rowSet(all, search: "", agent: .claude, hideChildRuns: false, showEmpty: false, sortOrder: byDate).folded == 2)
        // And the search narrows it as the table narrows.
        #expect(SessionsView.rowSet(all, search: "Beta", agent: nil, hideChildRuns: true, showEmpty: false, sortOrder: byDate).folded == 1)
        #expect(SessionsView.rowSet(all, search: "nothing", agent: nil, hideChildRuns: true, showEmpty: false, sortOrder: byDate).folded == 0)
    }

    /// The chip prints the count either way — a hidden row nothing counts is a dropped row — and says what an
    /// empty run is and what clicking does.
    @Test func theChipCountsWhetherOrNotTheRowsAreDrawn() {
        #expect(SessionCoverageCopy.emptyChip(21, showing: false) == "· 21 empty")
        #expect(SessionCoverageCopy.emptyChip(21, showing: true) == "· 21 empty shown")
        #expect(SessionCoverageCopy.emptyChip(1_234, showing: false) == "· \(1_234.formatted()) empty")
        let hidden = SessionCoverageCopy.emptyChipHelp(21, showing: false)
        #expect(hidden.contains("no model, no tokens, no turn"))
        #expect(hidden.contains("read only from the tail are never counted"))
        #expect(hidden.hasSuffix("Click to show them."))
        #expect(SessionCoverageCopy.emptyChipHelp(21, showing: true).hasSuffix("Click to fold them back out of the table."))
        #expect(SessionCoverageCopy.emptyChipHelp(1, showing: false).hasSuffix("Click to show it."))
        // A screen reader is read the count, not the separator the eye needs.
        #expect(SessionCoverageCopy.emptyChipAccessibility(21, showing: false) == "21 empty runs hidden")
        #expect(SessionCoverageCopy.emptyChipAccessibility(1, showing: true) == "1 empty run shown")
        // The window line it sits beside is unchanged.
        #expect(SessionCoverageCopy.windowLine(requestedDays: 90, shown: 994, totalling: true)
                == "Window asked for: last 90 days · \(994.formatted()) shown · ⊕ includes spawned runs")
        #expect(SessionCoverageCopy.windowLine(requestedDays: 30, shown: 3, totalling: false)
                == "Window asked for: last 30 days · 3 shown · own usage per row")
    }

    /// A screen whose every match was folded says so, rather than "No matching sessions" — which would be the
    /// one thing the fold promises never to do.
    @Test func everyMatchFoldedIsNotNoMatchingSessions() {
        let records = [run("blank-1", title: "leftovers"), run("blank-2", title: "leftovers")]
        let set = SessionsView.rowSet(records, search: "leftovers", agent: nil, hideChildRuns: true,
                                      showEmpty: false, sortOrder: byDate)
        #expect(set.rows.isEmpty && set.folded == 2)
        #expect(SessionCoverageCopy.allMatchesEmptyTitle(2) == "2 empty runs, and nothing else")
        #expect(SessionCoverageCopy.allMatchesEmptyTitle(1) == "1 empty run, and nothing else")
    }

    /// Round 5's acceptance for the line under the Sessions filters, with the empty-run chip on it: one line at the
    /// narrowest window's pane — in both chip states and both appearances, because the chip is the one thing on the line
    /// whose text changes length while the window is open.
    ///
    /// With `HERDWAY_UI_REVIEW_DIR` set, each of the four is written out as a PNG. That is how the *shown* state is
    /// photographed at all: nothing in a scripted launch can click the chip.
    @Test func theStatusLineIsStillOneLineWithTheChip() throws {
        let coverage: [AgentKind: SessionCoverage] = [
            .claude: SessionCoverage(filesSeen: 328, filesIndexed: 328, childFilesSeen: 1_118, childFilesIndexed: 1_118),
            .codex: SessionCoverage(filesSeen: 1_624, filesIndexed: 689, childFilesSeen: 975, childFilesIndexed: 975)]
        let strip = SessionCoverageCopy.strip(coverage: coverage,
                                              history: HistoryCoverage(requestedDays: 90, agents: [], commonDays: 90,
                                                                       commonStart: Date(timeIntervalSince1970: 1_780_272_000)))
        for scheme in [ColorScheme.light, .dark] {
            for showing in [false, true] {
                // This Mac on 2026-09-14: 1,017 top-level rows, 21 of them empty.
                let view = SessionStatusLine(
                    strip: strip, showsQuiet: true,
                    windowLine: SessionCoverageCopy.windowLine(requestedDays: 90, shown: showing ? 1_017 : 996,
                                                               totalling: true),
                    emptyFold: .init(count: 21, showing: showing),
                    showsCostLegend: true, vendorTotals: true)
                    .preferredColorScheme(scheme)
                let height = try layout(view, width: SessionCoverageStripTests.narrowestStatusWidth,
                                        name: "sessions-status-\(showing ? "shown" : "folded")-\(scheme)")
                #expect(height > 8, "the status line did not lay out at all (\(height) pt)")
                #expect(height < 22, "the empty-run chip made the status line taller than one line (\(height) pt)")
            }
        }
    }

    /// Lays the view out at a fixed width through auto layout and returns AppKit's height, writing the window
    /// out when `HERDWAY_UI_REVIEW_DIR` asks for it. Same shape as `RoundSevenPreviewLayoutTests.checkLayout`.
    private func layout(_ root: some View, width: CGFloat, name: String) throws -> CGFloat {
        let host = NSHostingView(rootView: root)
        host.translatesAutoresizingMaskIntoConstraints = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 120))
        window.contentView = container
        container.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.topAnchor.constraint(equalTo: container.topAnchor)])
        container.layoutSubtreeIfNeeded()
        if let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            window.setContentSize(NSSize(width: width, height: max(host.frame.height, 10)))
            container.layoutSubtreeIfNeeded()
            if let png = Snapshotter.capture(window) { try png.write(to: folder.appending(path: "\(name).png")) }
        }
        return host.frame.height
    }
}
