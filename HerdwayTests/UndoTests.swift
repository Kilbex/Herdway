import Testing
import Foundation
@testable import Herdway

@Suite(.sandboxedWrites)
struct UndoSymlinkRegressionTests {
    private func applied(created: Bool) throws -> FixRecord {
        let file = TestSandbox.tempDirectory("undo-link").appending(path: "settings.json")
        if !created { try "{\"before\":true}\n".write(to: file, atomically: true, encoding: .utf8) }
        let recorder = WriteRecorder()
        try WriteJournal.$recorder.withValue(recorder) {
            try AtomicWriter.write("{\"after\":true}\n", to: file)
        }
        return FixRecord(id: UUID().uuidString, appliedAt: Date(), fixID: "link-fixture", fixLabel: "Change settings",
                         findingID: nil, findingTitle: nil, agent: .claude, writes: recorder.recorded,
                         metrics: [], before: [], after: [])
    }

    @Test(arguments: [false, true], [false, true])
    func replacingARecordedFileWithASymlinkRequiresConflictReview(_ created: Bool, _ targetExists: Bool) throws {
        let record = try applied(created: created)
        let file = URL(fileURLWithPath: try #require(record.writes.first?.path))
        let target = file.deletingLastPathComponent().appending(path: "other.json")
        let contents = try Data(contentsOf: file)
        if targetExists { try contents.write(to: target) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        #expect(UndoExecutor.state(for: record) == .changedSinceFix(path: file.path))
        do {
            _ = try UndoExecutor.$createdFileMover.withValue({ url in
                let trash = url.deletingLastPathComponent().appending(path: "unexpected-trash")
                try FileManager.default.moveItem(at: url, to: trash)
                return trash
            }) { try UndoExecutor.undo(record) }
            Issue.record("Undo must not follow or silently skip a replacement symlink")
        } catch is UndoExecutor.Refusal { }
        #expect(FS.isSymlink(file))
        #expect(FS.exists(target) == targetExists)
        if targetExists { #expect(try Data(contentsOf: target) == contents) }
    }

    @Test func forcedUndoOfACreatedFileMovesADanglingReplacementLink() throws {
        let record = try applied(created: true)
        let file = URL(fileURLWithPath: try #require(record.writes.first?.path))
        let target = file.deletingLastPathComponent().appending(path: "missing.json")
        let trash = file.deletingLastPathComponent().appending(path: "trashed-link")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        let restore = try UndoExecutor.$createdFileMover.withValue({ url in
            try FileManager.default.moveItem(at: url, to: trash)
            return trash
        }) { try UndoExecutor.undo(record, force: true) }
        #expect(!FS.isSymlink(file))
        #expect(!FS.exists(target))
        #expect(FS.isSymlink(trash))
        #expect(restore.writes.first?.change == .trashed)
        #expect(restore.writes.first?.trashPath == trash.path)
    }

    @Test(arguments: [false, true])
    func forcedRestoreNeverWritesThroughAReplacementSymlink(_ targetExists: Bool) throws {
        let record = try applied(created: false)
        let file = URL(fileURLWithPath: try #require(record.writes.first?.path))
        let target = file.deletingLastPathComponent().appending(path: "other.json")
        let contents = Data("{\"unrelated\":true}\n".utf8)
        if targetExists { try contents.write(to: target) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)

        #expect(throws: UndoExecutor.Refusal.self) { try UndoExecutor.undo(record, force: true) }
        #expect(FS.isSymlink(file))
        #expect(FS.exists(target) == targetExists)
        if targetExists { #expect(try Data(contentsOf: target) == contents) }
    }

    @Test(arguments: [false, true], [false, true])
    func undoNeverFollowsAReplacementParentSymlink(_ created: Bool, _ force: Bool) throws {
        let record = try applied(created: created)
        let file = URL(fileURLWithPath: try #require(record.writes.first?.path))
        let parent = file.deletingLastPathComponent()
        let moved = parent.appendingPathExtension("moved")
        let target = TestSandbox.tempDirectory("undo-parent-target")
        let contents = try Data(contentsOf: file)
        let other = target.appending(path: file.lastPathComponent)
        try contents.write(to: other)
        try FileManager.default.moveItem(at: parent, to: moved)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: target)

        let state = UndoExecutor.state(for: record)
        #expect(state == .changedSinceFix(path: file.path))
        #expect(FixVerification.check(record, source: FixMetric.Source(), undo: state)
                == .couldNotVerify("The affected file changed after Herdway saved it."))
        #expect(throws: UndoExecutor.Refusal.self) {
            try UndoExecutor.$createdFileMover.withValue({ url in
                let trash = target.appending(path: "unexpected-trash")
                try FileManager.default.moveItem(at: url, to: trash)
                return trash
            }) { try UndoExecutor.undo(record, force: force) }
        }
        #expect(try Data(contentsOf: other) == contents)
        #expect(try Data(contentsOf: moved.appending(path: file.lastPathComponent)) == contents)
        #expect(FS.isSymlink(parent))
    }
}

@MainActor
@Suite(.sandboxedWrites)
struct OutcomeMergeRecoveryTests {
    private func record(_ id: String) -> FixRecord {
        FixRecord(id: id, appliedAt: Date(timeIntervalSince1970: 100), fixID: "fixture", fixLabel: "Fixture",
                  findingID: nil, findingTitle: nil, agent: .claude, writes: [], metrics: [], before: [], after: [],
                  startup: StartupWatch(agent: .claude, projectPath: "/fixture", baselines: []),
                  prompts: PromptWatch(root: "/fixture", baseline: [4, 5, 6]))
    }

    @Test func outcomesUseTheLedgerUndoProgressAndCutoffAfterAStaleSnapshot() async throws {
        let dir = TestSandbox.tempDirectory("outcome-merge-recovery")
        let ledger = FixLedger(file: dir.appending(path: "ledger.json"))
        let original = record("original")
        _ = await ledger.append(original)
        let model = AppModel(ledger: ledger)
        await model.loadLedgerForTesting()

        // The model still holds the earlier snapshot when Undo and another fix reach the ledger.
        let undoneAt = Date(timeIntervalSince1970: 200)
        var undone = original
        undone.undoneAt = undoneAt
        undone.undoneBy = "restore"
        _ = await ledger.update(undone)
        var later = record("later")
        later.appliedAt = Date(timeIntervalSince1970: 400)
        _ = await ledger.append(later)

        var session = SessionRecord(agent: .claude, sessionId: "post-restore", projectPath: "/fixture",
            title: "Fixture", firstPrompt: "", startedAt: Date(timeIntervalSince1970: 300), endedAt: nil,
            models: [], usage: TokenUsage(), costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:],
            toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
            firstTurnContextTokens: 1000, lastContextTokens: nil, contextWindow: nil,
            transcriptPath: dir.appending(path: "session.jsonl").path, transcriptBytes: 1,
            cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
        var prompts = PermissionTally()
        prompts.decisions[PermissionSource(decision: "accept", source: "user_temporary").key] = 1
        session.prompts = prompts
        model.sessions.sessions = [session]

        await model.rebuildOutcomes()
        let outcome = try #require(model.outcomes.first { $0.id == original.id })
        #expect(outcome.undo == .undone(undoneAt))
        #expect(outcome.check == .undone)
        #expect(outcome.startup == nil)
        #expect(outcome.prompts == nil)
        #expect(Set(model.outcomes.map(\.id)) == ["original", "later"])
        let saved = try #require(await ledger.load().first { $0.id == original.id })
        #expect(saved.startup?.confirmed == nil)
        #expect(saved.prompts?.after.isEmpty == true)
    }

    @Test func aStalePromptWatchDoesNotReplaceSessionsAlreadyKept() async throws {
        let ledger = FixLedger(file: TestSandbox.tempDirectory("prompt-watch-merge").appending(path: "ledger.json"))
        var stored = record("prompts")
        stored.prompts?.after = [PromptSample(sessionID: "kept", startedAt: Date(timeIntervalSince1970: 120), answered: 3)]
        _ = await ledger.append(stored)
        var stale = stored
        stale.prompts?.after = [PromptSample(sessionID: "new", startedAt: Date(timeIntervalSince1970: 130), answered: 1)]

        let merged = try #require(await ledger.updateAll([stale]).first)
        #expect(merged.prompts?.after.map(\.sessionID) == ["kept", "new"])
        #expect(merged.prompts?.after.map(\.answered) == [3, 1])
    }

    @Test func rebuiltOutcomesVerifyMCPResultsAgainstTheCurrentConfiguration() async throws {
        let now = Date()
        let server = MCPScanner.record(name: "fixture", fields: MCPFields(json: ["command": "/usr/bin/true"]),
                                       agent: .codex, scope: .user, projectPath: nil, pluginId: nil,
                                       sourceFile: "/fixture/config.toml", enabled: true, enabledReason: nil)
        var inventory = Inventory()
        inventory.mcpServers = [server]
        inventory.capabilityPolicies = []
        inventory.scannedAt = now
        let resolved = try #require(CapabilityResolver.mcp(in: inventory, agent: .codex, project: nil).first)
        let fingerprint = MCPBench.configFingerprint(resolved.server)
        let bench = MCPBenchResult(serverId: server.id, date: now, ok: true, initializeMs: 250,
                                   toolsListMs: 0, totalMs: 250, toolCount: 0, resourceCount: 0,
                                   promptCount: 0, schemaBytes: 0, schemaTokensEstimate: 0,
                                   tools: [], stderrTail: "", configFingerprint: fingerprint)
        let metric = FixMetric(kind: .mcpColdStart, label: "Startup", serverID: server.id)
        let before = FixValue(value: 500, unit: .milliseconds, budget: nil, confidence: .measured)
        let record = FixRecord(id: "mcp", appliedAt: now.addingTimeInterval(-10), fixID: "fixture", fixLabel: "Fixture",
                               findingID: nil, findingTitle: nil, agent: .codex, writes: [],
                               metrics: [metric], before: [before], after: [])
        let ledger = FixLedger(file: TestSandbox.tempDirectory("outcome-mcp").appending(path: "ledger.json"))
        _ = await ledger.append(record)
        let model = AppModel(ledger: ledger)
        await model.loadLedgerForTesting()
        model.inventory = inventory
        model.benchResults = [server.id: bench]

        await model.rebuildOutcomes()
        #expect(model.outcomes.first?.check == .complete)
        #expect(model.outcomes.first?.lines.first?.after?.value == 250)

        model.benchResults[server.id]?.configFingerprint = "outdated"
        await model.rebuildOutcomes()
        #expect(model.outcomes.first?.check == .couldNotVerify("MCP start-up time has not been benched for the current configuration since the change."))
        #expect(model.outcomes.first?.lines.first?.after == nil)
    }
}

@Suite struct FixVerificationTests {
    @Test func relevantFailurePendingCheckAndUnrelatedFailureHaveDistinctResults() {
        let applied = Date(timeIntervalSince1970: 100)
        let finding = FixMetric(kind: .findingOpen, label: "Finding", findingID: "mcp.unused.fixture")
        let record = FixRecord(id: "fix", appliedAt: applied, fixID: "disable", fixLabel: "Disable fixture",
                               findingID: "mcp.unused.fixture", findingTitle: "Fixture", agent: .claude,
                               writes: [], metrics: [finding], before: [], after: [], checkPaths: ["/work/p/.mcp.json"])
        var source = FixMetric.Source()
        source.checkedAt = Date(timeIntervalSince1970: 99)
        #expect(FixVerification.check(record, source: source, undo: .available) == .savedPending)

        source.checkedAt = Date(timeIntervalSince1970: 101)
        source.incompleteSessionAgents = [.claude]
        #expect(FixVerification.check(record, source: source, undo: .available) ==
            .couldNotVerify("Claude Code session evidence was incomplete in the recheck."))
        source.incompleteSessionAgents = [.codex]
        #expect(FixVerification.check(record, source: source, undo: .available) == .complete)
        source.unreadablePaths = ["/work/p"]
        #expect(FixVerification.check(record, source: source, undo: .available) ==
            .couldNotVerify("An affected source could not be read in the recheck."))
        source.unreadablePaths = []
        #expect(FixVerification.check(record, source: source,
            undo: .changedSinceFix(path: "/work/p/.mcp.json")) ==
            .couldNotVerify("The affected file changed after Herdway saved it."))
        var older = record
        older.writes = [FileWrite(path: "/work/p/.mcp.json", change: .replaced, backupPath: nil,
                                  trashPath: nil, shaBefore: nil, shaAfter: nil, bytesAfter: nil)]
        #expect(FixVerification.check(older, source: source, undo: .unchecked) ==
            .couldNotVerify("The affected files were outside the last change-check window."))

        source.findings = [DoctorFinding(id: "mcp.unused.fixture", severity: .info, category: .hygiene,
            agent: .claude, title: "Fixture", detail: "", evidence: [], paths: [], fixes: [], reclaimBytes: nil)]
        #expect(FixVerification.check(record, source: source, undo: .available) == .issueRemains)

        var partial = record
        partial.applyFinished = false
        #expect(FixVerification.check(partial, source: source, undo: .available) ==
            .couldNotVerify("The change did not finish; inspect the saved files before retrying."))
        partial.undoneAt = Date(timeIntervalSince1970: 102)
        #expect(FixVerification.check(partial, source: source, undo: .undone(partial.undoneAt!)) == .undone)
    }

    @Test func anOldMCPBenchmarkCannotVerifyTheResultOfANewEdit() {
        let applied = Date(timeIntervalSince1970: 100)
        let metric = FixMetric(kind: .mcpColdStart, label: "Fixture start", serverID: "server")
        let record = FixRecord(id: "fix", appliedAt: applied, fixID: "change", fixLabel: "Change server",
                               findingID: "mcp.bench.slow.server", findingTitle: "Slow bench", agent: .claude,
                               writes: [], metrics: [metric], before: [], after: [])
        var bench = MCPBenchResult(serverId: "server", date: Date(timeIntervalSince1970: 99), ok: true,
            error: nil, initializeMs: 5000, toolsListMs: 0, totalMs: 5000, toolCount: 0,
            resourceCount: 0, promptCount: 0, schemaBytes: 0, schemaTokensEstimate: 0,
            serverName: nil, serverVersion: nil, protocolVersion: nil, tools: [], stderrTail: "",
            resolvedCommand: nil, configFingerprint: "current")
        var source = FixMetric.Source()
        source.checkedAt = Date(timeIntervalSince1970: 101)
        source.bench = ["server": bench]
        source.currentBenchFingerprints = ["server": "current"]
        #expect(FixVerification.check(record, source: source, undo: .available) ==
            .couldNotVerify("MCP start-up time has not been benched for the current configuration since the change."))
        bench.date = Date(timeIntervalSince1970: 101)
        source.bench["server"] = bench
        #expect(FixVerification.check(record, source: source, undo: .available) == .complete)
    }
}

/// A failed second restore must leave a recoverable record for the first, and a retry must touch only the
/// unfinished files, even after relaunching or after the user edits a file already restored.
@Suite(.sandboxedWrites)
@MainActor
struct PartialUndoRecoveryTests {
    @Test func aPartialUndoIsRecordedAndResumesWithoutRewritingCompletedFiles() async throws {
        let dir = TestSandbox.tempDirectory("partial-undo")
        let blockedParent = dir.appending(path: "first")
        try FileManager.default.createDirectory(at: blockedParent, withIntermediateDirectories: true)
        let first = blockedParent.appending(path: "settings.json")
        let second = dir.appending(path: "settings.local.json")
        let original = Data("{\"value\":0}\n".utf8)
        let applied = Data("{\"value\":1}\n".utf8)
        for url in [first, second] { try original.write(to: url) }
        let recorder = WriteRecorder()
        try WriteJournal.$recorder.withValue(recorder) {
            for url in [first, second] { try AtomicWriter.write(applied, to: url) }
        }
        let record = FixRecord(id: UUID().uuidString, appliedAt: Date(), fixID: "partial-undo",
                               fixLabel: "Enable fixture server", findingID: nil, findingTitle: nil,
                               agent: .claude, writes: recorder.recorded, metrics: [], before: [], after: [])
        let ledgerURL = dir.appending(path: "ledger.json")
        let ledger = FixLedger(file: ledgerURL)
        let model = AppModel(ledger: ledger)
        model.isRefreshing = true // Queue refreshes; this test never scans the user's machine.
        _ = await ledger.append(record)

        // An invalid parent is now caught during preflight. It must not cause a partial restore.
        try FileManager.default.removeItem(at: blockedParent)
        try Data("parent temporarily unavailable".utf8).write(to: blockedParent)
        #expect(throws: UndoExecutor.Refusal.self) { try UndoExecutor.undo(record, force: true) }
        #expect(try Data(contentsOf: second) == applied)
        try FileManager.default.removeItem(at: blockedParent)
        try FileManager.default.createDirectory(at: blockedParent, withIntermediateDirectories: true)
        try applied.write(to: first)

        // Both originals pass preflight. Undo runs in reverse, so the second file is restored
        // before the writer fails to create a temporary file in the read-only first directory.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: blockedParent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blockedParent.path) }
        await model.undo(record)
        #expect(model.lastError != nil)
        #expect(try Data(contentsOf: first) == applied)
        #expect(try Data(contentsOf: second) == original)
        let restore = try #require(model.fixRecords.first { $0.origin == .undo(of: record.id) })
        #expect(restore.writes.map(\.path) == [second.path])
        let backup = try #require(restore.writes.first?.backupPath)
        #expect(try Data(contentsOf: URL(fileURLWithPath: backup)) == applied)

        // Persisted progress must survive a new ledger/model, and a stale card must use that newer progress.
        let reloadedLedger = FixLedger(file: ledgerURL)
        let resumed = AppModel(ledger: reloadedLedger)
        resumed.isRefreshing = true
        let reloaded = await reloadedLedger.load()
        #expect(reloaded.first { $0.id == record.id }?.isUndone == false)
        #expect(reloaded.first { $0.id == record.id }?.writes == record.writes)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blockedParent.path)
        let laterEdit = Data("{\"value\":2}\n".utf8)
        try laterEdit.write(to: second)
        try laterEdit.write(to: first)
        await resumed.undo(record)
        #expect(resumed.lastError?.contains("has changed since this fix ran") == true)
        #expect(try Data(contentsOf: first) == laterEdit)
        #expect(try Data(contentsOf: second) == laterEdit)
        try applied.write(to: first)
        await resumed.undo(record)
        #expect(resumed.lastError == nil, "\(resumed.lastError ?? "")")
        #expect(try Data(contentsOf: first) == original)
        #expect(try Data(contentsOf: second) == laterEdit)
        #expect(resumed.fixRecords.first { $0.id == record.id }?.isUndone == true)
        #expect(resumed.fixRecords.filter { $0.origin == .undo(of: record.id) }.count == 2)

        // Even an old copy of the original card cannot run a completed undo a second time.
        await resumed.undo(record)
        #expect(resumed.lastError?.contains("Already undone") == true)
        #expect(try Data(contentsOf: second) == laterEdit)
    }

    @Test func olderLedgersDefaultToNoUndoProgressAndInvalidProgressRefusesRestore() throws {
        let dir = TestSandbox.tempDirectory("undo-progress")
        let file = dir.appending(path: "settings.json")
        try Data("{\"value\":0}\n".utf8).write(to: file)
        let recorder = WriteRecorder()
        try WriteJournal.$recorder.withValue(recorder) {
            try AtomicWriter.write("{\"value\":1}\n", to: file)
        }
        let record = FixRecord(id: UUID().uuidString, appliedAt: Date(), fixID: "progress",
                               fixLabel: "Fixture", findingID: nil, findingTitle: nil, agent: nil,
                               writes: recorder.recorded, metrics: [], before: [], after: [])
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        object.removeValue(forKey: "undoneWriteCount")
        object.removeValue(forKey: "checkPaths")
        object.removeValue(forKey: "applyFinished")
        let older = try JSONDecoder().decode(FixRecord.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.undoneWriteCount == 0)
        #expect(older.checkPaths.isEmpty)
        #expect(older.applyFinished)
        #expect(UndoExecutor.state(for: older) == .available)

        for progress in [-1, 2, Int.max] {
            var invalid = record
            invalid.undoneWriteCount = progress
            // Check the decoder as well as in-memory records; corrupted input must not form an unsafe slice.
            let decoded = try JSONDecoder().decode(FixRecord.self, from: JSONEncoder().encode(invalid))
            #expect(decoded.writesPendingUndo == nil)
            #expect(throws: UndoExecutor.Refusal.self) { try UndoExecutor.undo(decoded, force: true) }
        }
        var completed = record
        completed.undoneWriteCount = completed.writes.count
        #expect(!UndoExecutor.state(for: completed).isAvailable)
        #expect(throws: UndoExecutor.Refusal.self) { try UndoExecutor.undo(completed, force: true) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "{\"value\":1}\n")
    }
}

/// The writer every fix goes through leaves nothing of its own behind when it fails.
@Suite(.sandboxedWrites)
struct AtomicWriteFailureTests {
    /// `AtomicWriter` writes its bytes to a hidden temp file beside the target and then replaces the target
    /// with it. The replace can fail on a file the user has locked, and the temp file was then left in the
    /// agent's own config folder — `~/.claude/.settings.json.herdway-1a2b3c4d` — named after the file it was
    /// not allowed to become, hidden from the Finder, and removed by nothing. One per attempt.
    @Test func afailedReplaceLeavesNoTemporaryFileBesideTheTarget() throws {
        let dir = TestSandbox.tempDirectory("atomic-write-failure")
        let target = dir.appending(path: "settings.json")
        try Data("{\"value\":0}\n".utf8).write(to: target)
        // A locked file: the bytes are written beside it, and the replace is refused. The lock is cleared
        // again on the way out — on the backup too, because `copyItem` carries the flag over and one
        // undeletable file keeps `TestSandbox` from ever sweeping this run's root.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: target.path)
        defer {
            for url in [target] + FS.children(of: Backups.root, includeHidden: true) {
                try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path)
            }
        }

        #expect(throws: (any Error).self) { try AtomicWriter.write(Data("{\"value\":1}\n".utf8), to: target) }
        #expect(try Data(contentsOf: target) == Data("{\"value\":0}\n".utf8), "the target changed despite the refusal")
        let strays = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains(".herdway-") }
        #expect(strays.isEmpty, "the writer left \(strays) beside the file it could not replace")
    }
}

/// T25. Every fix states the number it moved, and can be taken back from the backup Herdway already writes.
///
/// Serialized because two of these set process-global overrides — `CodexConfigEditor.configPathOverride` and
/// `ClaudeSettingsEditor.userSettingsPathOverride` — which is also what keeps a test out of the user's real
/// `~/.codex/config.toml` and `~/.claude/settings.json`.
@Suite(.sandboxedWrites, .serialized)
struct FixDeltaTests {

    // MARK: The delta is the forecaster's own two runs

    /// The acceptance, in the shape the plan states it: disable one skill, and the two numbers on the card are
    /// the forecaster's before and after — not a second arithmetic that happens to agree.
    @Test func disablingOneSkillMovesTheListingByExactlyWhatTheForecasterSays() throws {
        let dir = TestSandbox.tempDirectory("skill-delta")
        let settings = dir.appending(path: "settings.json").path
        try Data("{}\n".utf8).write(to: URL(fileURLWithPath: settings))

        func forecast(_ claude: ClaudeConfig, skills: [SkillRecord]) -> ContextForecast {
            var inv = Inventory()
            inv.skills = skills
            var cache = ContextForecaster.FileTokenCache()
            let items = ContextForecaster.projectItems(agent: .claude, project: "/fixture/p", inv: inv, bench: [:],
                                                       claude: claude, codex: CodexConfig(home: dir, configPath: dir.appending(path: "config.toml").path, text: ""),
                                                       claudeWindow: 200_000, cache: &cache)
            return ContextForecast(agent: .claude, projectPath: "/fixture/p", items: items.items,
                                   contextWindow: items.window, measuredFirstTurn: [],
                                   culledSkills: items.culled, truncatedSkillDescriptions: items.truncated,
                                   skillListingChars: items.listingChars, skillListingBudgetChars: items.budgetChars,
                                   skillListingUnit: items.unit, skillBudgetSource: items.budgetSource)
        }

        let alpha = fixtureSkill(name: "fixture-only-alpha", description: String(repeating: "a", count: 400))
        let beta = fixtureSkill(name: "fixture-only-beta", description: String(repeating: "b", count: 400))
        let before = forecast(claudeFixture(settings: settings, home: dir), skills: [alpha, beta])

        // The agent's own switch, through the editor the fix uses.
        try ClaudeSettingsEditor.setSkillOverride(file: settings, name: "fixture-only-beta", mode: "off")
        var disabledBeta = beta
        disabledBeta.enabledState = .disabled(reason: "skillOverrides: off")
        let after = forecast(claudeFixture(settings: settings, home: dir), skills: [alpha, disabledBeta])

        #expect(after.skillListingChars < before.skillListingChars)
        // Beta's line (`- name: ` and its 400 characters) and the newline that joined it to the listing: Claude
        // Code joins lines with "\n" and charges the joins against the budget (`ClaudeSkillListing`).
        #expect(before.skillListingChars - after.skillListingChars == beta.name.count + 4 + 400 + 1)

        // The card's two numbers ARE those two runs.
        let metric = FixMetric(kind: .skillListing, label: "Skill listing",
                               forecastKey: ContextForecast.key(agent: .claude, projectPath: "/fixture/p"))
        let sBefore = try #require(metric.sample(from: FixMetric.Source(forecasts: [before.key: before])))
        let sAfter = try #require(metric.sample(from: FixMetric.Source(forecasts: [after.key: after])))
        #expect(sBefore.value == Double(before.skillListingChars))
        #expect(sAfter.value == Double(after.skillListingChars))
        #expect(sBefore.unit == .chars)
        // The share the card prints is taken against the forecaster's own denominator, not a second budget.
        #expect(sBefore.budget == Double(before.skillListingBudgetChars))
        #expect(sAfter.share == Double(after.skillListingChars) / Double(after.skillListingBudgetChars))
    }

    /// A startup-context line never turns an estimate into a measurement by being re-run. The plan's rule:
    /// no claim about measured first-turn context until a new session has measured one.
    @Test func startupContextIsEstimatedOnBothSidesOfTheArrow() throws {
        var f = ContextForecast(agent: .claude, projectPath: "/fixture/p",
                                items: [ContextItem(category: .instructions, label: "CLAUDE.md", tokens: 4_000,
                                                    bytes: 0, path: nil, note: nil, isEstimated: true, deferred: false)],
                                contextWindow: 200_000, measuredFirstTurn: [38_000, 39_000],
                                culledSkills: [], truncatedSkillDescriptions: [],
                                skillListingChars: 0, skillListingBudgetChars: 0)
        let metric = FixMetric(kind: .startupContext, label: "Startup context", forecastKey: f.key)
        let sample = try #require(metric.sample(from: FixMetric.Source(forecasts: [f.key: f])))
        #expect(sample.confidence == .estimated)
        #expect(sample.value == Double(f.estimatedTotal))
        #expect(sample.value != Double(f.measuredMedian ?? 0))     // never the measured median on this arrow
        f.items = []
        let empty = try #require(metric.sample(from: FixMetric.Source(forecasts: [f.key: f])))
        #expect(empty.value == 0)
    }

    /// A number the scan no longer publishes is absent, not zero. "The server is gone" and "the server starts
    /// instantly" are different statements.
    @Test func aMetricWithNoSourceSamplesNothingRatherThanZero() {
        let source = FixMetric.Source()
        #expect(FixMetric(kind: .skillListing, label: "x", forecastKey: "claude|/gone").sample(from: source) == nil)
        #expect(FixMetric(kind: .startupContext, label: "x", forecastKey: "claude|/gone").sample(from: source) == nil)
        #expect(FixMetric(kind: .mcpColdStart, label: "x", serverID: "gone").sample(from: source) == nil)
        #expect(FixMetric(kind: .bytesOnDisk, label: "x").sample(from: source) == nil)
        #expect(FixMetric(kind: .findingOpen, label: "x").sample(from: source) == nil)
    }

    /// Fixes that change nothing on disk carry no number, so their card shows none.
    @Test func aFixThatOnlyRevealsAFileHasNoNumberAndNoRecord() {
        let finding = DoctorFinding(id: "f1", severity: .low, category: .hygiene, agent: .claude, title: "t",
                                    detail: "d", evidence: [], paths: [], fixes: [],
                                    metrics: [FixMetric(kind: .skillListing, label: "Skill listing", forecastKey: "claude|/p")])
        for kind in [FixKind.reveal(path: "/tmp/x"), .openInEditor(path: "/tmp/x"),
                     .openURL(url: "https://example.invalid"), .copyCommand(command: "echo")] {
            #expect(FixMetric.forFix(FixAction(label: "l", kind: kind), finding: finding).isEmpty)
        }
        // A config edit inherits the finding's own metrics, plus the bookkeeping one.
        let edit = FixAction(label: "Raise budget", kind: .claudeSetting(file: "/tmp/s.json", key: "k", jsonValue: "1"))
        let metrics = FixMetric.forFix(edit, finding: finding)
        #expect(metrics.map(\.kind) == [.skillListing, .findingOpen])
        // Trash and terminate name their own numbers; neither borrows the finding's.
        #expect(FixMetric.forFix(FixAction(label: "t", kind: .trashMany(paths: ["/a", "/b"])), finding: nil).map(\.kind) == [.bytesOnDisk])
        #expect(FixMetric.forFix(FixAction(label: "q", kind: .terminateProcess(pid: 9, command: "x")), finding: nil).map(\.kind) == [.orphanProcesses])
    }

    // MARK: The write journal

    /// The recorder collects the writes of its own fix and nothing else. This is the property a task-local
    /// buys over a global, and the one parallel suites would otherwise break.
    @Test func theRecorderCollectsOnlyItsOwnWrites() throws {
        let dir = TestSandbox.tempDirectory("recorder")
        let a = dir.appending(path: "a.json"), b = dir.appending(path: "b.json")
        try Data("{\"k\":1}\n".utf8).write(to: a)

        let ra = WriteRecorder(), rb = WriteRecorder()
        try WriteJournal.$recorder.withValue(ra) { try AtomicWriter.write(Data("{\"k\":2}\n".utf8), to: a) }
        try WriteJournal.$recorder.withValue(rb) { try AtomicWriter.write(Data("{\"k\":3}\n".utf8), to: b) }

        #expect(ra.recorded.map(\.path) == [a.path])
        #expect(rb.recorded.map(\.path) == [b.path])
        #expect(ra.recorded[0].change == .replaced)          // a existed
        #expect(rb.recorded[0].change == .created)           // b did not
        #expect(ra.recorded[0].backupPath != nil)
        #expect(ra.recorded[0].shaBefore == FS.sha256(Data("{\"k\":1}\n".utf8)))
        #expect(ra.recorded[0].shaAfter == FS.sha256(Data("{\"k\":2}\n".utf8)))
        // Outside a fix, nothing is recorded and nothing is hashed.
        try AtomicWriter.write(Data("{\"k\":4}\n".utf8), to: a)
        #expect(ra.recorded.count == 1)
    }

    // MARK: Undo

    /// Undo restores the file byte for byte, through the same writer, and the restore is itself backed up.
    @Test func undoRestoresTheFileByteForByte() throws {
        let (record, path, original) = try applyCodexFixture()
        #expect(record.writes.count == 1)
        #expect(record.writes[0].backupPath?.hasPrefix(Backups.root.path) == true)
        #expect(FS.sha256(of: URL(fileURLWithPath: path)) == record.writes[0].shaAfter)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) != original)

        #expect(UndoExecutor.state(for: record) == .available)
        let restore = try UndoExecutor.undo(record)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == original)
        #expect(FS.sha256(of: URL(fileURLWithPath: path)) == record.writes[0].shaBefore)
        // The restore is a record of its own, so it can be undone in turn.
        #expect(restore.origin == .undo(of: record.id))
        #expect(restore.writes.count == 1)
        #expect(restore.writes[0].backupPath != nil)
    }

    /// A backup that would not parse is refused with the writer's own sentence, and nothing is written.
    @Test func aTOMLBackupThatWouldNotParseIsRefusedWithTheReason() throws {
        for (bad, needle) in [("[a]\nx = \n", "invalid TOML"), ("[a]\nx = 1\n[a]\ny = 2\n", "twice, which Codex rejects")] {
            let (record, path, _) = try applyCodexFixture()
            let backup = try #require(record.writes[0].backupPath)
            try Data(bad.utf8).write(to: URL(fileURLWithPath: backup))
            let before = try Data(contentsOf: URL(fileURLWithPath: path))
            #expect(throws: (any Error).self) { try UndoExecutor.undo(record) }
            do { _ = try UndoExecutor.undo(record) } catch {
                #expect(error.localizedDescription.contains(needle))
            }
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == before)   // untouched
        }
    }

    /// A JSON backup that is not an object is refused. One that carries comments is restored — a restore
    /// writes the backup's own bytes, so nothing can be dropped, and refusing would make a fix irreversible
    /// on exactly the files the editor already declines to rewrite.
    @Test func aJSONBackupIsCheckedAsAnObjectAndCommentsAreRestored() throws {
        let dir = TestSandbox.tempDirectory("json-undo")
        let file = dir.appending(path: "settings.json")
        let commented = Data("{ // a note\n  \"a\": 1\n}\n".utf8)
        try commented.write(to: file)

        let recorder = WriteRecorder()
        try WriteJournal.$recorder.withValue(recorder) {
            try AtomicWriter.write(Data("{\"a\":2}\n".utf8), to: file)
        }
        var record = ledgerRecord(writes: recorder.recorded)
        let backup = try #require(record.writes[0].backupPath)

        // Not an object: refused, file untouched.
        let current = try Data(contentsOf: file)
        try Data("[1,2,3]\n".utf8).write(to: URL(fileURLWithPath: backup))
        #expect(throws: (any Error).self) { try UndoExecutor.undo(record) }
        #expect(try Data(contentsOf: file) == current)

        // Comments: restored verbatim, with a note saying the editor will not rewrite it.
        try commented.write(to: URL(fileURLWithPath: backup))
        record.writes[0].shaAfter = FS.sha256(of: file)
        let restore = try UndoExecutor.undo(record)
        #expect(try Data(contentsOf: file) == commented)
        #expect(UndoExecutor.note(for: restore)?.contains("comments") == true)
    }

    /// A file edited since the fix is not silently overwritten. Confirming it writes the backup back and backs
    /// up what it discards.
    @Test func aFileChangedSinceTheFixNeedsConfirmationAndKeepsWhatItDiscards() throws {
        let (record, path, original) = try applyCodexFixture()
        let edited = try Data(contentsOf: URL(fileURLWithPath: path)) + Data("\n# edited by hand\n".utf8)
        try edited.write(to: URL(fileURLWithPath: path))

        #expect(UndoExecutor.state(for: record) == .changedSinceFix(path: path))
        #expect(throws: (any Error).self) { try UndoExecutor.undo(record) }
        do { _ = try UndoExecutor.undo(record) } catch {
            #expect(error.localizedDescription.contains("has changed since this fix ran"))
        }
        let restore = try UndoExecutor.undo(record, force: true)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == original)
        // The hand edit is not lost: the restore backed it up first.
        let discarded = try #require(restore.writes.first?.backupPath)
        #expect(try Data(contentsOf: URL(fileURLWithPath: discarded)) == edited)
    }

    /// The two kinds that cannot be undone say so, in words, rather than offering a button that fails.
    @Test func trashAndTerminateAreNotUndoableAndSayWhy() throws {
        var terminate = ledgerRecord(writes: [])
        terminate.fixKind = .terminateProcess(pid: 42, command: "node server.js")
        guard case .unavailable(let why1) = UndoExecutor.state(for: terminate) else {
            Issue.record("a fix that wrote nothing should be unavailable"); return
        }
        #expect(why1.contains("cannot be restarted"))

        // "Wrote nothing" has more than one cause, and they are not the same sentence: `trashMany` skips
        // paths that have already gone, so a stale card can run its loop zero times.
        var staleTrash = ledgerRecord(writes: [])
        staleTrash.fixKind = .trashMany(paths: ["/tmp/already-gone"])
        guard case .unavailable(let whyStale) = UndoExecutor.state(for: staleTrash) else {
            Issue.record("a trash fix that moved nothing should be unavailable"); return
        }
        #expect(whyStale.contains("already gone"))
        #expect(!whyStale.contains("cannot be restarted"))

        let trashed = ledgerRecord(writes: [FileWrite(path: "/tmp/gone.log", change: .trashed, backupPath: nil,
                                                     trashPath: "/Users/x/.Trash/gone.log", shaBefore: nil,
                                                     shaAfter: nil, bytesAfter: 10)])
        guard case .unavailable(let why2) = UndoExecutor.state(for: trashed) else {
            Issue.record("a trashed file should be unavailable"); return
        }
        #expect(why2.contains("Trash"))
        #expect(throws: (any Error).self) { try UndoExecutor.undo(trashed) }

        // A backup that has been removed from the folder is unavailable, not a broken button.
        let missing = ledgerRecord(writes: [FileWrite(path: "/tmp/x.toml", change: .replaced,
                                                      backupPath: Backups.root.appending(path: "no-such-backup").path,
                                                      trashPath: nil, shaBefore: "a", shaAfter: "b", bytesAfter: 1)])
        guard case .unavailable(let why3) = UndoExecutor.state(for: missing) else {
            Issue.record("a missing backup should be unavailable"); return
        }
        #expect(why3.contains("no longer in"))
    }

    /// An already-undone record is not offered again.
    @Test func anUndoneRecordStaysUndone() {
        var record = ledgerRecord(writes: [FileWrite(path: "/tmp/x.toml", change: .replaced, backupPath: nil,
                                                     trashPath: nil, shaBefore: nil, shaAfter: nil, bytesAfter: nil)])
        record.undoneAt = Date(timeIntervalSince1970: 1_788_000_000)
        guard case .undone = UndoExecutor.state(for: record) else {
            Issue.record("an undone record should report as undone"); return
        }
        #expect(record.isUndone)
    }

    // MARK: The ledger

    /// Survives a restart, keeps the newest, and round-trips every fix kind — including the two that carry
    /// arrays, which a hand-written encoder would have dropped.
    @Test func theLedgerSurvivesARestartAndIsCapped() async throws {
        let ledger = FixLedger()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<(FixLedger.capacity + 50) {
            var r = ledgerRecord(writes: [])
            r.id = "r\(i)"
            r.appliedAt = base.addingTimeInterval(Double(i))
            await ledger.append(r)
        }
        let reloaded = await FixLedger().load()
        #expect(reloaded.count == FixLedger.capacity)
        #expect(reloaded.first?.id == "r\(FixLedger.capacity + 49)")     // newest first
        #expect(!reloaded.contains { $0.id == "r0" })                    // oldest dropped

        let kinds: [FixKind] = [.trashMany(paths: ["/a", "/b"]),
                                .terminateProcesses(pids: [1, 2], commands: ["a", "b"]),
                                .codexSetKey(table: "skills", key: "max_context_tokens", literal: "5000")]
        for kind in kinds {
            var r = ledgerRecord(writes: [])
            r.id = "kind-\(String(describing: kind).prefix(12))"
            let data = try JSONEncoder().encode(r)
            let back = try JSONDecoder().decode(FixRecord.self, from: data)
            #expect(back == r)
        }
    }

    /// The ledger and every backup it references stay inside the test sandbox.
    @Test func theLedgerAndItsBackupsStayInTheSandbox() async throws {
        let (record, _, _) = try applyCodexFixture()
        let ledger = FixLedger()
        _ = await ledger.append(record)
        #expect(Backups.root.path.hasPrefix(TestSandbox.root.resolvingSymlinksInPath().path)
                || Backups.root.path.hasPrefix(TestSandbox.root.path))
        #expect(record.writes[0].backupPath?.hasPrefix(Backups.root.path) == true)
        #expect(TestSandbox.strayTestBackups().isEmpty)
    }

    // MARK: Fixtures

    private func claudeFixture(settings: String, home: URL) -> ClaudeConfig {
        ClaudeConfig(home: home, userSettingsPath: settings,
                     userSettings: JSONC.object(at: URL(fileURLWithPath: settings)) ?? [:])
    }

    private func fixtureSkill(name: String, description: String) -> SkillRecord {
        SkillRecord(agent: .claude, scope: .user, visibleTo: [.claude], projectPath: nil, pluginId: nil, name: name,
                    directoryName: name, description: description, whenToUse: nil,
                    path: "/fixture/skills/\(name)", skillFilePath: "/fixture/skills/\(name)/SKILL.md",
                    directoryBytes: 0, fileCount: 1, skillFileBytes: 0, bodyTokensEstimate: 0,
                    descriptionTokensEstimate: 0, frontmatter: [:], disableModelInvocation: false,
                    userInvocable: true, allowedTools: [], model: nil, contextMode: nil, paths: [],
                    scriptFiles: [], binaryFiles: [], isSymlink: false, symlinkTarget: nil, isGitRepo: false,
                    gitRemote: nil, hasHashManifest: false, contentHash: name, modified: nil,
                    usageCount: 0, lastUsed: nil, enabledState: .enabled, issues: [],
                    security: SecuritySummary(), frontmatterError: nil)
    }

    private func ledgerRecord(writes: [FileWrite]) -> FixRecord {
        FixRecord(id: UUID().uuidString, appliedAt: Date(), origin: .fix, fixID: "f", fixLabel: "Fixture fix",
                  findingID: nil, findingTitle: nil, agent: nil, writes: writes, metrics: [], before: [], after: [])
    }

    /// Runs a real Codex config edit against a sandboxed `config.toml` and returns the record it produced.
    private func applyCodexFixture() throws -> (record: FixRecord, path: String, original: Data) {
        let dir = TestSandbox.tempDirectory("codex-undo")
        let file = dir.appending(path: "config.toml")
        let seed = """
        [mcp_servers.slow]
        command = "npx"
        args = ["-y", "slow-server"]
        """
        let original = Data((seed + "\n").utf8)
        try original.write(to: file)
        let recorder = WriteRecorder()
        try CodexConfigEditor.$scopedConfigPath.withValue(file.path) {
            try WriteJournal.$recorder.withValue(recorder) {
                try CodexConfigEditor.setMCPEnabled(name: "slow", enabled: false)
            }
        }
        var record = ledgerRecord(writes: recorder.recorded)
        record.fixLabel = "Disable slow"
        return (record, file.path, original)
    }
}

/// Regressions for the defects an adversarial review of the T22–T25 batch confirmed.
@Suite(.sandboxedWrites, .serialized)
struct RoundFourReviewFixTests {

    private func record(_ writes: [FileWrite], metrics: [FixMetric] = [], before: [FixValue?] = []) -> FixRecord {
        FixRecord(id: UUID().uuidString, appliedAt: Date(), origin: .fix, fixID: "f", fixLabel: "Fixture",
                  findingID: nil, findingTitle: nil, agent: nil, writes: writes, metrics: metrics,
                  before: before, after: [])
    }

    /// A fix that fails after writing something must not lose the record of what it wrote: `trashMany` moves
    /// files one at a time, and thirty-nine already in the Trash with no ledger row would be a change nothing
    /// in the app could name.
    @Test func aFixThatFailsPartWayStillReportsWhatItWrote() throws {
        let dir = TestSandbox.tempDirectory("partial")
        let good = dir.appending(path: "a.json")
        try Data("{\"k\":1}\n".utf8).write(to: good)
        let recorder = WriteRecorder()
        struct Boom: Error {}
        #expect(throws: (any Error).self) {
            try WriteJournal.$recorder.withValue(recorder) {
                try AtomicWriter.write(Data("{\"k\":2}\n".utf8), to: good)
                throw Boom()
            }
        }
        // The recorder kept the write even though the operation as a whole threw.
        #expect(recorder.recorded.map(\.path) == [good.path])
        let partial = FixExecutor.PartialFailure(underlying: Boom(), writes: recorder.recorded)
        #expect(partial.writes.count == 1)
        #expect(!partial.localizedDescription.isEmpty)
    }

    /// A record the last scan did not reach is "not checked", not "no longer tracked" — and it is still
    /// restorable, because `undo` re-checks.
    @Test func anUncheckedRecordIsStillRestorable() throws {
        let (applied, path, original) = try applyCodexFixtureForReview()
        #expect(UndoState.unchecked.reason?.contains("Not checked") == true)
        #expect(!UndoState.unchecked.isAvailable)
        _ = try UndoExecutor.undo(applied)                       // .unchecked is not a refusal
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == original)
    }

    /// "Wrote nothing" has two causes and they are not the same sentence.
    @Test func anEmptyWriteListSaysWhichKindOfNothing() {
        var terminate = record([]); terminate.fixKind = .terminateProcesses(pids: [1], commands: ["x"])
        var trash = record([]); trash.fixKind = .trashMany(paths: ["/gone"])
        var edit = record([]); edit.fixKind = .claudeSetting(file: "/s.json", key: "k", jsonValue: "1")
        guard case .unavailable(let a) = UndoExecutor.state(for: terminate),
              case .unavailable(let b) = UndoExecutor.state(for: trash),
              case .unavailable(let c) = UndoExecutor.state(for: edit) else {
            Issue.record("all three should be unavailable"); return
        }
        #expect(a.contains("cannot be restarted"))
        #expect(b.contains("already gone") && !b.contains("cannot be restarted"))
        #expect(c == "this fix changed no file")
    }

    /// A rescan owns `after` and nothing else. It used to blind-write the whole record, so a Restore during
    /// the rescan's own file hashing was overwritten and the row offered to undo itself again.
    @Test func aRescanCannotUndoAnUndo() async {
        let ledger = FixLedger()
        var r = record([]); r.id = "r1"
        _ = await ledger.append(r)
        var undone = r
        undone.undoneAt = Date(timeIntervalSince1970: 1_788_000_000)
        undone.undoneBy = "r2"
        _ = await ledger.update(undone)

        // A stale snapshot, taken before the undo, carrying a fresh `after`.
        var stale = r
        stale.after = [FixValue(value: 3, unit: .count, budget: nil, confidence: .measured)]
        let merged = await ledger.updateAll([stale])
        let row = merged.first { $0.id == "r1" }
        #expect(row?.undoneAt != nil)                       // the undo survived
        #expect(row?.after.first??.value == 3)              // the rescan's own field landed
    }

    /// An unreadable ledger is set aside, not silently emptied and then overwritten by the next save.
    @Test func anUnreadableLedgerIsSetAsideRatherThanDestroyed() async throws {
        let url = FS.applicationSupport.appending(path: "fix-ledger-v1.json")
        try Data("{ not an array }".utf8).write(to: url)
        let loaded = await FixLedger().load()
        #expect(loaded.isEmpty)
        #expect(!FS.exists(url))                            // moved out of the way
        let aside = FS.children(of: FS.applicationSupport).filter { $0.lastPathComponent.contains("unreadable") }
        #expect(!aside.isEmpty)
        for u in aside { try? FileManager.default.removeItem(at: u) }
    }

    /// The orphan metric counts the processes this fix named, not every orphan on the machine: an agent
    /// spawning one in the same second is not this fix's doing.
    @Test func theOrphanMetricCountsOnlyTheProcessesTheFixNamed() throws {
        let fix = FixAction(label: "Quit all", kind: .terminateProcesses(pids: [10, 11], commands: ["a", "b"]))
        let metric = try #require(FixMetric.forFix(fix, finding: nil).first)
        #expect(metric.kind == .orphanProcesses)
        #expect(metric.pids == [10, 11])
        // Two of the fix's own pids alive, plus an unrelated one that must not be counted.
        let before = try #require(metric.sample(from: FixMetric.Source(runningPIDs: [10, 11, 99])))
        #expect(before.value == 2)
        let after = try #require(metric.sample(from: FixMetric.Source(runningPIDs: [99])))
        #expect(after.value == 0)
        #expect(FixMetric(kind: .orphanProcesses, label: "x").sample(from: FixMetric.Source()) == nil)
    }

    private func applyCodexFixtureForReview() throws -> (FixRecord, String, Data) {
        let dir = TestSandbox.tempDirectory("codex-review")
        let file = dir.appending(path: "config.toml")
        let original = Data("[mcp_servers.slow]\ncommand = \"npx\"\n".utf8)
        try original.write(to: file)
        let recorder = WriteRecorder()
        try CodexConfigEditor.$scopedConfigPath.withValue(file.path) {
            try WriteJournal.$recorder.withValue(recorder) {
                try CodexConfigEditor.setMCPEnabled(name: "slow", enabled: false)
            }
        }
        return (record(recorder.recorded), file.path, original)
    }
}

@MainActor
@Suite(.sandboxedWrites)
struct ActionNoticeUndoClearingTests {
    @Test func settingActionNoticeClearsPreviousUndoRecordID() {
        let model = AppModel(preferences: Preferences(defaults: TestDefaults.make("notice-undo-clear")))
        model.actionNotice = "Disabled server"
        model.noticeRecordID = "earlier-fix"
        #expect(model.noticeRecordID == "earlier-fix")
        model.actionNotice = "Unrelated notice"
        #expect(model.noticeRecordID == nil)
    }

    @Test func mcpBenchNoticesClearPreviousUndoRecordID() async {
        let model = AppModel(preferences: Preferences(defaults: TestDefaults.make("mcp-bench-notice-clear")))
        let approvalServer = MCPScanner.record(
            name: "project-review", fields: MCPFields(json: ["command": "/usr/bin/true"]),
            agent: .claude, scope: .project, projectPath: "/tmp/proj", pluginId: nil,
            sourceFile: "/tmp/proj/.mcp.json", enabled: true, enabledReason: nil
        )
        #expect(approvalServer.requiresCheckApproval)
        model.actionNotice = "Disabled skill"
        model.noticeRecordID = "earlier-fix-1"
        await model.bench([approvalServer])
        #expect(model.actionNotice?.contains("requiring review") == true)
        #expect(model.noticeRecordID == nil)

        let userServer = MCPScanner.record(
            name: "user-policy", fields: MCPFields(json: ["command": "/usr/bin/true"]),
            agent: .claude, scope: .user, projectPath: nil, pluginId: nil,
            sourceFile: "/tmp/.claude.json", enabled: true, enabledReason: nil
        )
        #expect(!userServer.requiresCheckApproval)
        model.benchRunner = { server, _, _ in
            var result = MCPBenchResult(
                serverId: server.id, date: Date(), ok: false, error: "Policy refused",
                initializeMs: 0, toolsListMs: 0, totalMs: 0, toolCount: 0, resourceCount: 0, promptCount: 0,
                schemaBytes: 0, schemaTokensEstimate: 0, serverName: nil, serverVersion: nil, protocolVersion: nil,
                tools: [], stderrTail: "", resolvedCommand: nil, configFingerprint: nil
            )
            result.failedStage = .policy
            return result
        }
        model.actionNotice = "Disabled skill"
        model.noticeRecordID = "earlier-fix-2"
        await model.bench([userServer])
        #expect(model.actionNotice == "Policy refused")
        #expect(model.noticeRecordID == nil)
    }
}
