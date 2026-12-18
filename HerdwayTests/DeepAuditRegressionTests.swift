import Foundation
import MemoPierKit
import Testing
@testable import Herdway

// Regression tests for the deep codebase audit fixes across Antigravity, Sessions, Quota, Pricing,
// Doctor, Security, Writes/Undo, Project Memory, and App state.

// MARK: - Antigravity diagnostics & protobuf decoding

@Suite(.sandboxedWrites)
struct DeepAuditAntigravityTests {
    /// Field 140.1 (`args`) precedes field 140.2 (`result`) in protobuf wire order. Scanning raw payload bytes
    /// matched `"Command exited with code 1"` inside `CommandLine` and misreported a passing command as failed.
    @Test func genericCommandExitReadsResultFieldNotArguments() throws {
        var passingWithPhraseInArgs = ProtoWriter()
        passingWithPhraseInArgs.message(140) { generic in
            generic.message(1) { args in
                args.string(1, "CommandLine")
                args.string(2, #"grep "Command exited with code 1" foo.swift"#)
            }
            generic.message(2) { result in
                result.string(1, "Command exited with code 0\nCommand output:\nCommand exited with code 99")
            }
        }
        var failingWithNegativeExit = ProtoWriter()
        failingWithNegativeExit.message(140) { generic in
            generic.message(1) { args in
                args.string(1, "CommandLine")
                args.string(2, #"echo "Command exited with code 0""#)
            }
            generic.message(2) { result in
                result.string(1, "Command exited with code -15\nCommand output:\nterminated")
            }
        }
        let root = TestSandbox.tempDirectory("ag-exit-fields").appending(path: "antigravity-cli")
        let file = try AntigravityFixture.conversation("exit-fields", in: root, requests: [.init(input: 30, output: 5, cacheRead: 15)], edits: [
            .init(tool: "run_command", arguments: ["CommandLine": #"grep "Command exited with code 1" foo.swift"#, "Cwd": "/work/ag"],
                  type: 132, payload: passingWithPhraseInArgs),
            .init(tool: "run_command", arguments: ["CommandLine": #"echo "Command exited with code 0""#, "Cwd": "/work/ag"],
                  type: 132, payload: failingWithNegativeExit),
        ])
        let record = try #require(AntigravityConversations.parse(.init(file: file, product: "antigravity-cli"), projects: [:]).record)
        #expect(record.commandExecutions == .init(run: 2, failed: 1), "\(String(describing: record.commandExecutions))")
    }

    /// A negative proto3 `int32`/`int64` varint (two's-complement 10-byte encoding) must decode negative rather than
    /// clamping to `Int.max`, and negative token counts must clamp to zero rather than `readableCountLimit`.
    @Test func negativeSignedVarintDecodesSignedInsteadOfIntMax() throws {
        var w = ProtoWriter()
        w.varint(1, UInt64(bitPattern: Int64(-1)))
        w.varint(2, UInt64(bitPattern: Int64(-42)))
        let msg = try #require(ProtoMessage(Data(w.bytes)))
        #expect(msg.int(1) == -1)
        #expect(msg.int(2) == -42)
        #expect(msg.count(1) == 0)
        #expect(msg.count(2) == 0)
    }

    /// `"Resets in 500ms"` must not be parsed as 500 minutes (30,000 seconds).
    @Test func resetsInRejectsMillisecondsAsMinutesAndHandlesSpacedDurations() {
        #expect(AntigravityDiagnostics.resetsIn("Rate limited. Resets in 500ms.") == nil)
        #expect(AntigravityDiagnostics.resetsIn("Individual quota reached. Resets in 4h34m12s.") == TimeInterval(4 * 3600 + 34 * 60 + 12))
        #expect(AntigravityDiagnostics.resetsIn("Resets in 2d 3h 15m.") == TimeInterval(2 * 86_400 + 3 * 3600 + 15 * 60))
        #expect(AntigravityDiagnostics.resetsIn("Resets in 1.5s.") == 1.5)
    }

    /// When the newest user input step exceeds the 512 KB SQL cap, `lastWords` must mark `promptNotRead` instead of
    /// silently falling back to an older user prompt.
    @Test func oversizedNewestPromptMarksPromptNotReadInsteadOfReturningStalePrompt() throws {
        let root = TestSandbox.tempDirectory("ag-oversized-prompt").appending(path: "antigravity-cli")
        let file = try AntigravityFixture.conversation("oversized", in: root, requests: [.init(input: 30, output: 5, cacheRead: 15)])
        var older = ProtoWriter()
        older.int(1, 14); older.int(4, 3)
        older.message(19) { $0.string(2, "OLD PROMPT") }
        var huge = ProtoWriter()
        huge.int(1, 14); huge.int(4, 3)
        huge.message(19) { $0.string(2, String(repeating: "A", count: 600_000)) }
        try AntigravityFixture.exec(file, "UPDATE steps SET step_payload = X'\(older.hex)' WHERE idx = 0")
        try AntigravityFixture.exec(file, "INSERT INTO steps (idx, step_type, metadata, step_payload) VALUES (10, 14, X'', X'\(huge.hex)')")
        let words = AntigravityDiagnostics.lastWords(file.path, limit: 65_536)
        #expect(words.prompt == nil)
        #expect(words.promptNotRead)
    }

    /// Older `conversation_summaries.db` schemas without `not_fully_idle` must remain queryable with `liveLockIDs`.
    @Test func summariesReadWorksWithoutNotFullyIdleColumn() throws {
        let db = TestSandbox.tempDirectory("ag-legacy-summaries").appending(path: "conversation_summaries.db")
        try AntigravityFixture.exec(db, """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT,
                status TEXT,
                last_modified_time TEXT
            );
            INSERT INTO conversation_summaries VALUES ('c1', 'Running task', 'CASCADE_RUN_STATUS_RUNNING', '2026-12-13 10:00:00+00:00');
            """)
        let rows = try AntigravitySummaries.read(db, liveLockIDs: ["c2"]).get()
        #expect(rows.count == 1)
        #expect(rows.first?.id == "c1")
    }
}

// MARK: - Sessions, calibration, Copilot, Cursor edits, GitState, Quota, Pricing

@Suite(.sandboxedWrites)
struct DeepAuditSessionsAndMeasureTests {
    /// A user record holding both a `tool_result` and a sibling `text` block must not enter single-tool calibration.
    @Test func mixedToolResultAndTextBlockIsExcludedFromToolCalibration() throws {
        let url = TestSandbox.tempDirectory("calib-mixed").appending(path: "\(UUID().uuidString).jsonl")
        let toolOut = String(repeating: "a", count: 200)
        let extraText = String(repeating: "b", count: 4_000)
        try [
            #"{"parentUuid":"p","type":"assistant","requestId":"req_A","sessionId":"s1","cwd":"/tmp/p","timestamp":"2026-12-13T10:00:00.000Z","message":{"model":"claude-opus-5-5","stop_reason":"tool_use","usage":{"input_tokens":0,"cache_read_input_tokens":1000,"cache_creation_input_tokens":0,"output_tokens":100},"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}"#,
            #"{"type":"user","sessionId":"s1","timestamp":"2026-12-13T10:00:02.000Z","message":{"role":"user","content":[{"tool_use_id":"t1","type":"tool_result","content":"\#(toolOut)","is_error":false},{"type":"text","text":"\#(extraText)"}]}}"#,
            #"{"parentUuid":"p","type":"assistant","requestId":"req_B","sessionId":"s1","cwd":"/tmp/p","timestamp":"2026-12-13T10:00:03.000Z","message":{"model":"claude-opus-5-5","stop_reason":"tool_use","usage":{"input_tokens":0,"cache_read_input_tokens":3000,"cache_creation_input_tokens":0,"output_tokens":50},"content":[{"type":"tool_use","id":"t2","name":"Bash","input":{}}]}}"#,
        ].joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        let record = try #require(ClaudeTranscripts.parse(url))
        #expect(record.toolCalibration["Bash"] == nil)
    }

    /// `CopilotUsage.add` must retain `.reasoning` in `observed` when a contributing model recorded reasoning tokens.
    @Test func copilotUsagePreservesObservedReasoningCounter() {
        var usage = CopilotUsage()
        let counts = CopilotModelCounts(requests: 2, input: 100, output: 80, cacheRead: 20, cacheWrite: 0, reasoning: 40,
                                        observed: [.input, .output, .cacheRead, .cacheWrite, .reasoning])
        usage.add(model: "gpt-5", counts)
        #expect(usage.availability.observed.contains(.reasoning))
        #expect(usage.usage.reasoning == 40)
    }

    /// `CursorEdits.path` must normalize absolute paths containing `..` so traversal escapes cannot classify as inside project.
    @Test func cursorEditPathNormalizesParentTraversal() {
        var call = CursorEdits.Call(name: "edit_file_v2")
        call.paths = ["/Users/me/proj/../.ssh/authorized_keys"]
        let resolved = CursorEdits.path(call, workspace: "/Users/me/proj")
        #expect(resolved == "/Users/me/.ssh/authorized_keys")
    }

    /// `QuotaReader.recentRollouts` and `readCodex` must discover and read compressed `.jsonl.zst` rollouts.
    @Test func quotaReaderDiscoversCompressedRecentRollouts() throws {
        let now = Date()
        let cal = QuotaReader.gregorianCalendar
        let c = cal.dateComponents([.year, .month, .day], from: now)
        let codexHome = TestSandbox.tempDirectory("quota-recent-zst")
        let dayDir = codexHome.appending(path: String(format: "sessions/%04d/%02d/%02d", c.year!, c.month!, c.day!))
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
        let resets = Int(now.timeIntervalSince1970) + 3_600
        let content = #"{"timestamp":"\#(stamp)","type":"session_meta","payload":{"id":"z1","cwd":"/fixture"}}"# + "\n"
            + #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":67.0,"window_minutes":300,"resets_at":\#(resets)},"plan_type":"pro"}}}"# + "\n"
        let zstURL = dayDir.appending(path: "rollout-compressed.jsonl.zst")
        try Self.zstdRaw(content).write(to: zstURL)
        let found = QuotaReader.recentRollouts(home: codexHome, now: now)
        #expect(found.contains { $0.lastPathComponent == "rollout-compressed.jsonl.zst" })
        // Even if an indexed session still names the uncompressed `.jsonl` path, `readCodex` resolves `.jsonl.zst`.
        var index = SessionIndex()
        index.sessions = [
            SessionRecord(agent: .codex, sessionId: "z1", projectPath: "/fixture", title: "z1", firstPrompt: "",
                          startedAt: now.addingTimeInterval(-120), endedAt: now.addingTimeInterval(-60),
                          models: [], usage: TokenUsage(), costEstimate: nil, turns: 1, userMessages: 1,
                          toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                          firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                          transcriptPath: dayDir.appending(path: "rollout-compressed.jsonl").path,
                          transcriptBytes: 100, cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
        ]
        let read = QuotaReader.readCodex(sessions: index, recentRollouts: [], now: now)
        #expect(read.windows.contains { $0.usedPercent == 67 })
    }

    /// Minimal single-block raw Zstandard frame (RFC 8878 §3.1.1.2) for fixture tests.
    private static func zstdRaw(_ text: String) -> Data {
        let body = Data(text.utf8)
        var out = Data([0x28, 0xB5, 0x2F, 0xFD, 0xE0])
        var size = UInt64(body.count).littleEndian
        withUnsafeBytes(of: &size) { out.append(contentsOf: $0) }
        let header = UInt32(1) | UInt32(body.count) << 3
        out.append(contentsOf: [UInt8(header & 0xFF), UInt8((header >> 8) & 0xFF), UInt8((header >> 16) & 0xFF)])
        out.append(body)
        return out
    }

    /// A tier modifier after a date stamp (`gpt-4.1-2025-04-14-mini`) must not inherit base model pricing.
    @Test func pricingRejectsTierSuffixAfterDateStamp() {
        #expect(Pricing.price(for: "gpt-4.1-2025-04-14") != nil)
        #expect(Pricing.price(for: "gpt-4.1-2025-04-14-mini") == nil)
        #expect(Pricing.price(for: "gpt-4.1-20250414-pro") == nil)
    }

    /// `DoctorEngine.quotaFindings` must surface vendor-flagged medium warnings even below 80%.
    @Test func doctorReportsVendorWarningBelowEightyPercent() async {
        var snap = QuotaSnapshot()
        snap.windows = [QuotaWindow(agent: .claude, label: "7-day", usedPercent: 55,
                                    resetsAt: Date().addingTimeInterval(3_600), windowSeconds: 7 * 86_400,
                                    fetchedAt: Date(), plan: nil, source: "~/.claude.json", note: nil,
                                    key: "weekly_all", vendorSeverity: "warning")]
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(),
                                                     forecasts: [:], bench: [:], disk: DiskReport(), quota: snap)
        let quota = findings.filter { $0.id.hasPrefix("quota.") }
        #expect(quota.count == 1)
        #expect(quota.first?.severity == .medium)
    }

    /// Piped heredocs (`cat <<'EOF' | bash`) must increment depth by 1, not jump straight to `depthLimit`.
    @Test func pipedHeredocInspectsNestedShellCommand() {
        let cmd = """
            cat <<'EOF' | bash
            sh -c 'rm -rf ~'
            EOF
            """
        let kinds = Set(CommandReview.review(cmd, cwd: "/Users/me/proj", project: "/Users/me/proj", home: "/Users/me").map(\.kind))
        #expect(kinds.contains(.recursiveDelete))
    }

    /// A Markdown table row containing `curl` followed by a newline and `bash` must not trigger `exfil.pipe-shell`.
    @Test func markdownTableWithCurlDoesNotTriggerPipeToShell() {
        let markdown = """
            | Tool | Purpose |
            | curl | Fetch URLs |
            bash is available on macOS.
            """
        let rules = Set(SecurityScanner.scan(text: markdown, file: "/s/SKILL.md", isCode: false).map(\.rule))
        #expect(!rules.contains("exfil.pipe-shell"))
    }

    /// `GitPass.run` must not reuse a cached checkout whose `logSince` is newer than the oldest edit requested now.
    @Test func gitPassRefreshesWhenOlderEditRequiresWiderLogWindow() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let root = "/work/repo"
        let file = "/work/repo/a.swift"
        let recent = now.addingTimeInterval(-3_600)
        let older = now.addingTimeInterval(-5 * 86_400)
        let loc = GitLocation.checkout(root: root, relative: "a.swift", exists: true, folderExists: true)
        var recentTally = FileEditTally(edits: 1)
        recentTally.place = .insideProject; recentTally.changedAt = recent
        var olderTally = FileEditTally(edits: 1)
        olderTally.place = .insideProject; olderTally.changedAt = older
        let runner: GitRunner = { args, _, _ in
            if args.contains("status") { return ShellResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false, duration: 0) }
            if args.contains("ls-files") { return ShellResult(status: 0, stdout: Data("a.swift\0".utf8), stderr: Data(), timedOut: false, duration: 0) }
            return ShellResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false, duration: 0)
        }
        let first = await GitPass.run([GitPass.Asking(session: "s1", at: recent, files: [file: recentTally])],
                                      previous: GitSnapshot(), force: false, run: runner,
                                      locate: { _, _ in loc }, isLocal: { _ in true }, now: now)
        #expect(first.asked == 1)
        // Same path and same newest timestamp, plus an older session edit 5 days back: must re-query git log.
        let second = await GitPass.run([
            GitPass.Asking(session: "s1", at: recent, files: [file: recentTally]),
            GitPass.Asking(session: "s2", at: older, files: [file: olderTally]),
        ], previous: first.snapshot, force: false, run: runner,
           locate: { _, _ in loc }, isLocal: { _ in true }, now: now.addingTimeInterval(10))
        #expect(second.asked == 1)
        #expect(second.kept == 0)
    }

    /// Concurrent `parseISO8601` calls across standard and non-standard formats must not crash or return wrong dates.
    @Test func concurrentISO8601ParsingIsThreadSafe() async {
        let samples = [
            "2026-12-13T10:00:00.123Z",
            "2026-12-13T10:00:00+02:00",
            "2026-12-13t10:00:00z",
            "",
            "not-a-date",
        ]
        await withTaskGroup(of: Int.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    var ok = 0
                    for _ in 0..<200 {
                        if QuotaReader.parseISO8601(samples[0]) != nil { ok += 1 }
                        if QuotaReader.parseISO8601(samples[1]) != nil { ok += 1 }
                        _ = QuotaReader.parseISO8601(samples[2])
                        if QuotaReader.parseISO8601(samples[3]) == nil { ok += 1 }
                        if QuotaReader.parseISO8601(samples[4]) == nil { ok += 1 }
                    }
                    return ok
                }
            }
            var total = 0
            for await count in group { total += count }
            #expect(total == 16 * 200 * 4)
        }
    }
}

// MARK: - Writes, Undo, Memory & App layer

@Suite(.sandboxedWrites)
struct DeepAuditWritesMemoryAndAppTests {
    /// Removing multiple matching elements with `JSONSplice.removeElement` must not use invalidated `String.Index` values.
    @Test func jsonSpliceRemovesMultipleElementsSafely() throws {
        let original = "{\n  \"disabledMcpjsonServers\": [\n    \"dup\",\n    \"keep\",\n    \"dup\"\n  ]\n}\n"
        let edited = try #require(JSONSplice.apply([.removeElement(path: ["disabledMcpjsonServers"], value: "dup")], to: original))
        let parsed = try #require(JSONC.parse(Data(edited.utf8)) as? [String: Any])
        #expect(parsed.stringArray("disabledMcpjsonServers") == ["keep"])
    }

    /// Creating a file inside a non-existent subdirectory under a symlinked parent must record the physical path so Undo succeeds.
    @Test func atomicWriterAndUndoSucceedUnderSymlinkedMissingParent() throws {
        let base = TestSandbox.tempDirectory("atomic-symlink-parent")
        let realRoot = base.appending(path: "real-work")
        let linkRoot = base.appending(path: "link-work")
        try FileManager.default.createDirectory(at: realRoot.appending(path: "proj"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkRoot, withDestinationURL: realRoot)
        let target = linkRoot.appending(path: "proj/.claude/settings.local.json")
        let recorder = WriteRecorder()
        try WriteJournal.$recorder.withValue(recorder) {
            try AtomicWriter.write(Data("{\"enabled\":true}\n".utf8), to: target, backup: false)
        }
        let write = try #require(recorder.recorded.first)
        #expect(write.change == .created)
        #expect(!write.path.contains("/link-work/"), "recorded path should resolve symlinked ancestor: \(write.path)")
        let record = FixRecord(id: "r1", appliedAt: Date(), fixID: "f1", fixLabel: "test",
                               fixKind: .claudeSkillOverride(name: "s", mode: "off"),
                               findingID: "test", findingTitle: "test", agent: .claude,
                               writes: [write], metrics: [], before: [], after: [])
        #expect(UndoExecutor.state(for: record) == .available)
    }

    /// `SessionScopeCache` must clear stale cached scopes when `starts` is empty after registry invalidation.
    @Test func sessionScopeCacheClearsEntriesWhenEmptyAfterInvalidation() throws {
        var cache = SessionScopeCache()
        let dir = TestSandbox.tempDirectory("scope-cache-clear")
        let f1 = dir.appending(path: "p1.json")
        let f2 = dir.appending(path: "p2.json")
        try Data("a".utf8).write(to: f1)
        try Data("ab".utf8).write(to: f2)
        let stamp1 = try #require(ScopeRegistryStamp(f1))
        let stamp2 = try #require(ScopeRegistryStamp(f2))
        let first = cache.scopes(starts: ["/proj/a": Date()], stamp: stamp1) { _ in
            ["/proj/a": SessionMemoryScope(path: "/proj/a", groupIdentity: "g1", enabled: true, readable: true)]
        }
        #expect(first.count == 1)
        let second = cache.scopes(starts: [:], stamp: stamp2) { _ in [:] }
        #expect(second.isEmpty)
    }

    /// `WorkNoteComposer.changedFiles` must omit a path equal to `root` itself so relative file paths are never empty.
    @Test func workNoteComposerDropsPathEqualToRoot() {
        var tally = FileEditTally(edits: 1)
        tally.place = .insideProject
        let root = "/Users/me/proj"
        let files = [ChangedFile(path: root, tally: tally, sources: []),
                     ChangedFile(path: root + "/src/a.swift", tally: tally, sources: [])]
        let kept = WorkNoteComposer.changedFiles(files, root: root)
        #expect(kept.map(\.path) == [root + "/src/a.swift"])
    }

    /// `DiagnosticReport.databaseReads` must abbreviate home paths appearing inside SQLite error notes too.
    @Test func diagnosticReportShortensHomeInDatabaseNotes() {
        let entry = SQLite.Journal.Entry(at: Date(timeIntervalSince1970: 1_800_000_000),
                                         note: "could not open /Users/alice/.codex/state_5.sqlite")
        let lines = DiagnosticReport.databaseReads([("/Users/alice/.codex/state_5.sqlite", entry)], home: "/Users/alice")
        #expect(lines.count == 1)
        #expect(!lines[0].contains("/Users/alice"))
        #expect(lines[0].contains("~/.codex/state_5.sqlite"))
    }

    /// `UpdateCheck.evaluate` must treat redirects differing only in host case as same-host redirects (`to: nil`).
    @Test func updateCheckTreatsRedirectHostCaseInsensitively() {
        let url = URL(string: "https://example.com/feed.json")!
        let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil,
                                       headerFields: ["Location": "https://EXAMPLE.COM/v2/feed.json"])!
        let state = UpdateCheck.evaluate(data: Data(), response: response, host: "example.com",
                                         current: BuildStamp(version: "2.3.0", build: "217", revision: nil))
        #expect(state == .failed(.redirected(host: "example.com", to: nil)))
    }

    /// `CapabilityViewData` must include Antigravity `surface` in its cache key, and `revealCapability` must clear it.
    @MainActor
    @Test func capabilityViewDataAndRevealRespectAntigravitySurfaceFilter() {
        let appSkill = SkillRecord(agent: .antigravity, scope: .user, visibleTo: [.antigravity], projectPath: nil, pluginId: nil,
                                   name: "app-skill", directoryName: "app-skill", description: "App skill", whenToUse: nil,
                                   path: "/Users/me/.gemini/antigravity/skills/app-skill",
                                   skillFilePath: "/Users/me/.gemini/antigravity/skills/app-skill/SKILL.md",
                                   directoryBytes: 100, fileCount: 1, skillFileBytes: 100, bodyTokensEstimate: 10,
                                   descriptionTokensEstimate: 5, frontmatter: [:], disableModelInvocation: false,
                                   userInvocable: true, allowImplicitInvocation: true, allowedTools: [], model: nil,
                                   contextMode: nil, paths: [], scriptFiles: [], binaryFiles: [], isSymlink: false,
                                   symlinkTarget: nil, isGitRepo: false, gitRemote: nil, hasHashManifest: false,
                                   contentHash: "h1", modified: nil, usageCount: 0, lastUsed: nil, enabledState: .enabled,
                                   issues: [], security: SecuritySummary(), frontmatterError: nil)
        let cliSkill = SkillRecord(agent: .antigravity, scope: .user, visibleTo: [.antigravity], projectPath: nil, pluginId: nil,
                                   name: "cli-skill", directoryName: "cli-skill", description: "CLI skill", whenToUse: nil,
                                   path: "/Users/me/.gemini/antigravity-cli/skills/cli-skill",
                                   skillFilePath: "/Users/me/.gemini/antigravity-cli/skills/cli-skill/SKILL.md",
                                   directoryBytes: 100, fileCount: 1, skillFileBytes: 100, bodyTokensEstimate: 10,
                                   descriptionTokensEstimate: 5, frontmatter: [:], disableModelInvocation: false,
                                   userInvocable: true, allowImplicitInvocation: true, allowedTools: [], model: nil,
                                   contextMode: nil, paths: [], scriptFiles: [], binaryFiles: [], isSymlink: false,
                                   symlinkTarget: nil, isGitRepo: false, gitRemote: nil, hasHashManifest: false,
                                   contentHash: "h2", modified: nil, usageCount: 0, lastUsed: nil, enabledState: .enabled,
                                   issues: [], security: SecuritySummary(), frontmatterError: nil)
        var inventory = Inventory()
        inventory.skills = [appSkill, cliSkill]
        let cache = CapabilityViewData()
        var browser = CapabilityBrowserState(agent: .antigravity, surface: .app)
        let first = cache.rows(.skills, inventory: inventory, revision: 1, browser: browser, context: .all)
        browser.surface = .agy
        let second = cache.rows(.skills, inventory: inventory, revision: 1, browser: browser, context: .all)
        guard case .skills(let appRows) = first, case .skills(let cliRows) = second else {
            Issue.record("Expected skill rows")
            return
        }
        #expect(appRows.map(\.name) == ["app-skill"])
        #expect(cliRows.map(\.name) == ["cli-skill"])

        let model = AppModel(preferences: Preferences(defaults: TestDefaults.make("surface-reveal")))
        model.inventory = inventory
        model.capabilityBrowser.agent = .antigravity
        model.capabilityBrowser.surface = .ide
        model.revealCapability(.skill(cliSkill.id))
        #expect(model.capabilityBrowser.surface == .all)
    }

    /// `ClaudeFollowRunner` must preserve `.rescan` over `.noteChange` and use the queued run's timestamp.
    @Test func claudeFollowRunnerPreservesBroaderTriggerAndQueuedTimestamp() async throws {
        let project = try JSONDecoder().decode(ManagedProject.self, from: Data("""
            {"id":"p1","root":"/tmp/p1","enabled":true,"initialized":true,"bindings":[],"storeIdentity":"s1","generation":1}
            """.utf8))
        final class MockClient: ClaudeFollowClient, @unchecked Sendable {
            let project: ManagedProject
            let lock = NSLock()
            var syncCount = 0
            let release = AsyncStream<Void>.makeStream()
            init(project: ManagedProject) { self.project = project }
            func followingProjects() async throws -> [ManagedProject] { [project] }
            func syncClaude(project: String) async throws -> MemoryJSON {
                let first = lock.withLock { syncCount += 1; return syncCount == 1 }
                if first {
                    for await _ in release.stream { break }
                }
                return .object([:])
            }
        }
        let client = MockClient(project: project)
        let runner = ClaudeFollowRunner()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let firstTask = Task { await runner.run(client: client, trigger: .launch, now: t0) }
        try? await Task.sleep(for: .milliseconds(30))
        // Queue a rescan 120 seconds later while the first run is in flight.
        await runner.run(client: client, trigger: .rescan, now: t0.addingTimeInterval(120))
        client.release.continuation.yield()
        client.release.continuation.finish()
        await firstTask.value
        let calls = client.lock.withLock { client.syncCount }
        #expect(calls == 2, "queued run at t0+120s must not reuse stale t0 and get throttled")
    }
}
