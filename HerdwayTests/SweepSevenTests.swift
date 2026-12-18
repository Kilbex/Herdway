import Foundation
import Testing
@testable import Herdway

// The seventh sweep of the production code (2026-09-09). Seven defects.
//
// Five are this project's usual family — one measurement described two ways, or a sentence whose subject is
// not the number that produced it. Two are new: a store that a build could no longer read, and an automatic
// bench keyed on the wrong clock.
//
// Every test here fails against the code as it stood before its fix, and each one says so by re-applying the
// old expression beside the new one rather than by asserting that a stash would have failed.

// MARK: - 1 · "Hooks took 0 ms"

@Suite struct SweepSevenLatencyTitleTests {

    /// The shape that produced it: no API time recorded, no hooks timed, and 31 s of MCP cold start measured
    /// by Herdway's own bench. `localMs` is hooks **plus** that bench, so the finding's filter admits the
    /// project on the bench alone — and the title then reported the hooks, which were nothing.
    private var benchOnly: LatencyBreakdown {
        var b = LatencyBreakdown(projectPath: "/Users/x/Desktop/proj", sessionId: nil, when: nil,
                                 apiMs: 0, apiWithoutRetriesMs: 0, toolMs: 40_000, wallMs: 0,
                                 hookMs: 0, hookCount: 0, mcpColdStartMs: 31_000,
                                 mcpServersMeasured: 2, mcpServersUnmeasured: 0)
        b.apiDurationRecorded = false
        return b
    }

    @Test func theTitleDoesNotReportHooksThatTookNothing() {
        let b = benchOnly
        // A separate bench no longer admits a project into a same-session timing finding.
        #expect(b.accountedMs == 40_000)
        #expect(b.localShare == nil)
        #expect(b.localMs == 0)

        // What the title said before the fix, re-applied here so the failure is the old expression's.
        let old = "Hooks took \(Format.duration(b.hookMs / 1000)) in the last session in proj"
        #expect(old == "Hooks took 0 ms in the last session in proj")

        let title = DoctorEngine.latencyTitle(b)
        #expect(title != old)
        #expect(title == "No hook timing recorded for proj's last session")
    }

    /// The two branches that were already right stay right.
    @Test func theOtherTwoTitlesAreUnchanged() {
        var withHooks = benchOnly
        withHooks.hookMs = 10_547
        withHooks.hookCount = 405
        #expect(DoctorEngine.latencyTitle(withHooks) == "Hooks took 10.5 s in the last session in proj")

        var withAPI = benchOnly
        withAPI.apiMs = 100_000
        withAPI.apiWithoutRetriesMs = 100_000
        withAPI.apiDurationRecorded = true
        withAPI.hookMs = 10_547
        withAPI.hookCount = 405
        let share = try! #require(withAPI.localShare)
        #expect(DoctorEngine.latencyTitle(withAPI)
                == "Recorded hooks were \(LatencyBreakdown.shareText(share)) of API + tool + hook time in proj's last session")
    }

    /// The property, over the whole branch: whatever the split, the title never states a duration of zero.
    @Test func noAdmittedProjectIsTitledWithAZero() {
        for hooks in stride(from: 0.0, through: 40_000, by: 5_000) {
            for cold in stride(from: 0.0, through: 40_000, by: 5_000) {
                var b = benchOnly
                b.hookMs = hooks
                b.hookCount = hooks > 0 ? 1 : 0
                b.mcpColdStartMs = cold
                guard b.accountedMs > 60_000, (b.localShare ?? 0) >= 0.2 || b.localMs > 30_000 else { continue }
                #expect(!DoctorEngine.latencyTitle(b).contains("0 ms"), "hooks \(hooks) cold \(cold)")
            }
        }
    }
}

// MARK: - 2 · "including the 0 runs they spawned"

@Suite struct SweepSevenQuotaClauseTests {

    private func session(_ id: String, parent: String? = nil, tokens: Int = 1_000) -> SessionRecord {
        var r = SessionRecord(agent: .claude, sessionId: id, projectPath: "/p/one", title: "t", firstPrompt: "",
                              startedAt: Date().addingTimeInterval(-600), endedAt: Date().addingTimeInterval(-300),
                              models: ["claude-opus-5"], usage: TokenUsage(input: tokens), costEstimate: 1,
                              turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                              agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                              lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id)",
                              transcriptBytes: 1, cliVersion: nil, gitBranch: nil, isSubagent: parent != nil,
                              source: nil, resumeCommand: nil)
        r.parentSessionId = parent
        return r
    }

    private var window: QuotaWindow {
        var w = QuotaWindow(agent: .claude, label: "5-hour", usedPercent: 92,
                            resetsAt: Date().addingTimeInterval(3600), windowSeconds: 5 * 3600,
                            fetchedAt: Date(), plan: nil, source: "~/.claude.json", note: nil)
        w.key = "session"
        return w
    }

    /// One session, nothing spawned. The card printed no clause at all; the Doctor printed the count anyway.
    @Test func aWindowWithNothingSpawnedSaysNothingAboutSpawnedRuns() async {
        let burn = QuotaBurn.build(sessions: [session("a")], in: window)
        #expect(burn.startedInWindow == 1 && burn.spawnedRuns == 0 && burn.carriedOver == 0)
        #expect(burn.sessionsClause == "1 session in the window")
        #expect(burn.spawnedClause.isEmpty)
        #expect(burn.carriedOverClause.isEmpty)

        // The Doctor's own clause before the fix, re-applied: it counted where there was nothing to count.
        let old = ", including the \(burn.spawnedRuns) run\(burn.spawnedRuns == 1 ? "" : "s") they spawned"
        #expect(old == ", including the 0 runs they spawned")

        var idx = SessionIndex()
        idx.sessions = [session("a")]
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: idx, forecasts: [:],
                                                     bench: [:], disk: DiskReport(),
                                                     quota: QuotaSnapshot(windows: [window], readAt: Date()),
                                                     environment: [:])
        let quota = try! #require(findings.first { $0.id.hasPrefix("quota.") })
        #expect(!quota.detail.contains("0 run"))
        #expect(quota.detail.contains("1 session in the window, largest first."))
    }

    /// With runs to report, both surfaces report them — and in one another's words, because there is now one
    /// set of clauses rather than two copies of it.
    @Test func theClausesAppearWhenThereIsSomethingToCount() {
        let burn = QuotaBurn.build(sessions: [session("a"), session("a1", parent: "a"), session("a2", parent: "a"),
                                              session("orphan", parent: "gone")], in: window)
        #expect(burn.sessionsClause == "1 session in the window")
        #expect(burn.spawnedClause == ", including 2 spawned runs")
        #expect(burn.carriedOverClause == ", plus 1 run of sessions that started earlier")
        // The card's line, assembled from the same three clauses.
        let card = burn.sessionsClause + " · \(Format.tokens(burn.tokenTotal)) tokens"
            + burn.spawnedClause + burn.carriedOverClause
        #expect(card.hasPrefix("1 session in the window · "))
        #expect(card.hasSuffix("tokens, including 2 spawned runs, plus 1 run of sessions that started earlier"))
    }
}

// MARK: - 3 · the automatic bench respawned every Claude server on every scan

@Suite struct SweepSevenAutoBenchTests {

    private func server(command: String = "/bin/echo", args: [String] = [], sourceFile: String) -> MCPServerRecord {
        MCPScanner.record(name: "gh", fields: MCPFields(json: ["command": command, "args": args]),
                          agent: .claude, scope: .user, projectPath: nil, pluginId: nil,
                          sourceFile: sourceFile, enabled: true, enabledReason: nil)
    }

    private func result(for s: MCPServerRecord, at date: Date, ok: Bool = true, fingerprint: String?) -> MCPBenchResult {
        MCPBenchResult(serverId: s.id, date: date, ok: ok, error: nil, initializeMs: 10, toolsListMs: 5,
                       totalMs: 20, toolCount: 1, resourceCount: 0, promptCount: 0, schemaBytes: 10,
                       schemaTokensEstimate: 3, serverName: nil, serverVersion: nil, protocolVersion: nil,
                       tools: [], stderrTail: "", resolvedCommand: s.resolvedCommand,
                       configFingerprint: fingerprint)
    }

    /// A server declared in `~/.claude.json` — where `claude mcp add` writes both user- and local-scope
    /// servers — and a state file Claude Code has rewritten since the bench. Nothing about the server changed.
    @Test func aRewrittenStateFileDoesNotRespawnTheServer() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "herdway-sweep7-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appending(path: ".claude.json")
        try "{}".write(to: state, atomically: true, encoding: .utf8)

        let s = server(sourceFile: state.path)
        let benchedAt = Date().addingTimeInterval(-3600)
        let r = result(for: s, at: benchedAt, fingerprint: MCPBench.configFingerprint(s))

        // Claude Code writes the file again, as it does after every session.
        try "{\"projects\":{}}".write(to: state, atomically: true, encoding: .utf8)
        let mtime = try #require(FS.modificationDate(state))
        #expect(mtime > benchedAt)

        // The old rule, re-applied: the file moved, so every server in it was spawned again.
        let old = (FS.modificationDate(URL(fileURLWithPath: s.sourceFile)).map { $0 > r.date } ?? false)
            || (!r.ok && Date().timeIntervalSince(r.date) > 86_400)
        #expect(old, "the old rule is expected to have re-benched here")

        #expect(!AppModel.benchIsDue(s, result: r))
    }

    /// What must still re-bench: a server nobody has measured, a server whose command or arguments changed,
    /// and a failure old enough to be worth retrying.
    @Test func aChangedServerIsStillDue() {
        let s = server(sourceFile: "/tmp/config.toml")
        #expect(AppModel.benchIsDue(s, result: nil))

        let fresh = result(for: s, at: Date(), fingerprint: MCPBench.configFingerprint(s))
        #expect(!AppModel.benchIsDue(s, result: fresh))

        let moved = server(command: "/usr/bin/env", args: ["node", "server.js"], sourceFile: "/tmp/config.toml")
        #expect(MCPBench.configFingerprint(moved) != MCPBench.configFingerprint(s))
        #expect(AppModel.benchIsDue(moved, result: fresh))

        let staleFailure = result(for: s, at: Date().addingTimeInterval(-2 * 86_400), ok: false,
                                  fingerprint: MCPBench.configFingerprint(s))
        #expect(AppModel.benchIsDue(s, result: staleFailure))

        // A result from a build that recorded no fingerprint is re-benched once, which is what gives it one.
        let legacy = result(for: s, at: Date(), fingerprint: nil)
        #expect(AppModel.benchIsDue(s, result: legacy))
    }

    /// The digest is what is written to disk, not the environment it was taken over.
    @Test func theFingerprintDoesNotCarryTheEnvironment() {
        var s = server(sourceFile: "/tmp/x")
        s.env = ["GITHUB_TOKEN": "ghp_secret_value"]
        let fp = MCPBench.configFingerprint(s)
        #expect(!fp.contains("ghp_secret_value"))
        #expect(fp.count == 16)
        var other = s
        other.env = ["GITHUB_TOKEN": "ghp_another"]
        #expect(MCPBench.configFingerprint(other) != fp)
    }

    @Test func changingAnHTTPHeaderRebenchesWithoutStoringItsSecret() {
        var server = server(sourceFile: "/tmp/http-server.json")
        server.headers = ["Authorization": "Bearer first-secret"]
        let fingerprint = MCPBench.configFingerprint(server)
        let previous = result(for: server, at: Date(), fingerprint: fingerprint)
        #expect(!fingerprint.contains("first-secret"))
        #expect(!AppModel.benchIsDue(server, result: previous))

        server.headers["Authorization"] = "Bearer second-secret"
        #expect(MCPBench.configFingerprint(server) != fingerprint)
        #expect(AppModel.benchIsDue(server, result: previous))
    }

    /// A stored result from before the field existed still decodes. A defaulted `String` would not have:
    /// Swift's synthesized decoder throws `keyNotFound` rather than falling back to a property's default.
    @Test func aStoredResultWithoutTheFieldStillDecodes() throws {
        let json = """
        {"serverId":"claude|user||/x/.claude.json|gh","date":780000000,"ok":true,"initializeMs":10,
         "toolsListMs":5,"totalMs":20,"toolCount":1,"resourceCount":0,"promptCount":0,"schemaBytes":10,
         "schemaTokensEstimate":3,"tools":[],"stderrTail":""}
        """
        let decoded = try JSONDecoder().decode(MCPBenchResult.self, from: Data(json.utf8))
        #expect(decoded.configFingerprint == nil)
        #expect(decoded.toolCount == 1)
    }
}

// MARK: - 4 · a fix ledger written before `fixKind` existed

@Suite struct SweepSevenLedgerDecodingTests {

    /// Swift's synthesized `init(from:)` does not fall back to a property's default value when the key is
    /// missing; it throws `keyNotFound`. Stated here as the fact the rest of this suite rests on, because the
    /// comments that relied on the opposite were written in good faith.
    @Test func aDefaultValueIsNotAMigration() {
        struct T: Codable { var a: Int; var b: Int = 7 }
        #expect((try? JSONDecoder().decode(T.self, from: Data(#"{"a":1}"#.utf8))) == nil)
    }

    /// A row as an earlier build wrote it: no `fixKind`, no `origin`. It threw, `FixLedger.load` set the whole
    /// ledger aside as unreadable, and an upgrade lost every recorded fix and every Undo button on it.
    @Test func aLedgerRowFromAnEarlierBuildDecodes() throws {
        let json = """
        [{"id":"r1","appliedAt":"2026-09-01T10:00:00Z","fixID":"Raise budget to 2 %|…","fixLabel":"Raise budget to 2 %",
          "findingID":"context.culled.abc","findingTitle":"3 skill descriptions are silently dropped",
          "writes":[{"path":"/Users/x/.claude/settings.json","change":"replaced","backupPath":"/b/1.json",
                     "shaAfter":"deadbeef","bytesAfter":42}],
          "metrics":[],"before":[],"after":[]}]
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let rows = try decoder.decode([FixRecord].self, from: Data(json.utf8))
        #expect(rows.count == 1)
        #expect(rows[0].fixLabel == "Raise budget to 2 %")
        #expect(rows[0].fixKind == .reveal(path: ""))
        #expect(rows[0].origin == .fix)
        #expect(rows[0].writes.first?.backupPath == "/b/1.json")
    }

    /// A row written now still round-trips, and the encoder still writes every key.
    @Test func aRowWrittenNowRoundTrips() throws {
        let record = FixRecord.applied(FixAction(label: "Move to Trash", kind: .trash(path: "/x"), destructive: true),
                                       label: "Move to Trash", finding: nil,
                                       writes: [FileWrite(path: "/x", change: .trashed, backupPath: nil,
                                                          trashPath: "/T/x", shaBefore: nil, shaAfter: nil,
                                                          bytesAfter: 9)],
                                       metrics: [], before: [], at: Date(timeIntervalSince1970: 780_000_000))
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let data = try encoder.encode([record])
        #expect(String(decoding: data, as: UTF8.self).contains("fixKind"))
        let back = try decoder.decode([FixRecord].self, from: data)
        #expect(back == [record])
    }
}

// MARK: - 5 · a store that is there and will not open

@Suite(.sandboxedWrites)
struct SweepSevenUnreadableStoreTests {

    /// A FIFO is the reproducible stand-in for any open that answers with no bytes — a stalled volume, or a
    /// scan that has already spent `GuardedIO`'s timeout budget on some other file.
    private func makeUnreadable(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(mkfifo(url.path, 0o644) == 0)
    }

    @Test func anUnreadableLedgerIsSetAsideRatherThanOverwritten() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "herdway-sweep7-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        try await FS.$scopedApplicationSupport.withValue(root) {
            let ledger = FS.applicationSupport.appending(path: "fix-ledger-v1.json")
            try makeUnreadable(ledger)
            #expect(FS.exists(ledger))
            // The old rule, re-applied: a nil read was indistinguishable from an absent file.
            #expect(FS.readData(ledger) == nil)

            let rows = await FixLedger().load()
            #expect(rows.isEmpty)
            // The file that could not be read is still on disk, under a name that says so — not replaced by the
            // next save.
            #expect(!FS.exists(ledger))
            let aside = FS.children(of: root).map(\.lastPathComponent).filter { $0.hasPrefix("fix-ledger-v1.unreadable-") }
            #expect(aside.count == 1, "expected the ledger to be set aside, found \(FS.children(of: root).map(\.lastPathComponent))")
        }
    }

    @Test func anAbsentLedgerIsJustAnAbsentLedger() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "herdway-sweep7-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        await FS.$scopedApplicationSupport.withValue(root) {
            _ = FS.applicationSupport
            #expect(await FixLedger().load().isEmpty)
            #expect(FS.children(of: root).allSatisfy { !$0.lastPathComponent.contains("unreadable") })
        }
    }

    @Test func anUnreadableQuotaHistoryIsSetAsideRatherThanOverwritten() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "herdway-sweep7-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        try await FS.$scopedApplicationSupport.withValue(root) {
            let store = FS.cachesDirectory.appending(path: QuotaHistory.fileName)
            try makeUnreadable(store)
            #expect(FS.readData(store) == nil)

            // The samples of a scan that runs while the store cannot be read must not replace what is in it.
            let history = QuotaHistory()
            _ = await history.record([QuotaSample(window: "claude|weekly_all", at: Date(), usedPercent: 48, resetsAt: nil)])
            #expect(!FS.exists(store) || FS.fileSize(store) > 0)
            let aside = FS.children(of: FS.cachesDirectory).map(\.lastPathComponent)
                .filter { $0.hasPrefix(QuotaHistory.unreadablePrefix) }
            #expect(aside.count == 1, "expected the store to be set aside, found \(FS.children(of: FS.cachesDirectory).map(\.lastPathComponent))")
        }
    }
}

// MARK: - 6 · the Doctor's order was not total

@Suite struct SweepSevenFindingOrderTests {

    private func finding(_ id: String) -> DoctorFinding {
        DoctorFinding(id: id, severity: .high, category: .context, agent: .claude,
                      title: "CLAUDE.md is oversized", detail: id, evidence: [], paths: [], fixes: [])
    }

    /// Two projects with an oversized `CLAUDE.md` tie on every key the comparator had — the title is the
    /// *file's* name — and `sorted(by:)` is not documented as stable, so the order was whatever order the
    /// findings happened to be appended in. Several families are appended from a dictionary walk.
    @Test func twoIdenticallyTitledFindingsKeepAFixedOrder() {
        let a = finding("context.instr./a/CLAUDE.md"), b = finding("context.instr./b/CLAUDE.md")
        func old(_ f: [DoctorFinding]) -> [String] {
            f.sorted { ($0.severity, $0.category.rawValue, $0.title) > ($1.severity, $1.category.rawValue, $1.title) }.map(\.id)
        }
        func new(_ f: [DoctorFinding]) -> [String] {
            f.sorted { ($0.severity, $0.category.rawValue, $0.title, $0.id) > ($1.severity, $1.category.rawValue, $1.title, $1.id) }.map(\.id)
        }
        #expect(old([a, b]) != old([b, a]), "the old comparator is expected to have followed the input order")
        #expect(new([a, b]) == new([b, a]))
    }

    /// The same, through the Doctor itself: two projects with an oversized `CLAUDE.md`. Both findings carry
    /// the same severity, category and title — the title is the file's name — and only their ids differ, so
    /// before the fix the pair came out in whatever order the inventory happened to list them in.
    @Test func theDoctorsOwnOrderIsIndependentOfArrivalOrder() async {
        func oversized(_ project: String) -> InstructionFileRecord {
            InstructionFileRecord(kind: .claudeMd, path: "\(project)/CLAUDE.md", projectPath: project,
                                  loadedBy: [.claude], loadPolicy: .always, lines: 627, bytes: 71_000,
                                  tokensEstimate: 17_800, imports: [], missingImports: [], description: nil,
                                  modified: nil, warnings: ["627 lines; over the recommended 200 lines"])
        }
        func ids(_ files: [InstructionFileRecord]) async -> [String] {
            var inv = Inventory()
            inv.instructionFiles = files
            return await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:],
                                                 bench: [:], disk: DiskReport(), environment: [:])
                .filter { $0.id.hasPrefix("context.instr.") }.map(\.id)
        }
        let a = oversized("/p/alpha"), b = oversized("/p/beta")
        let forward = await ids([a, b]), reversed = await ids([b, a])
        #expect(forward.count == 2)
        #expect(Set(forward) == Set(reversed))
        #expect(forward == reversed, "\(forward) against \(reversed)")
    }
}

// MARK: - 7 · "Enable for Claude" on a skill Claude's switch cannot reach

@Suite struct SweepSevenSkillSwitchTests {

    private func skill(_ state: EnabledState) -> SkillRecord {
        SkillRecord(agent: .claude, scope: .user, visibleTo: [.claude], projectPath: nil, pluginId: nil,
                    name: "lint-rules", directoryName: "lint-rules", description: "d", whenToUse: nil,
                    path: "/s/lint-rules", skillFilePath: "/s/lint-rules/SKILL.md", directoryBytes: 1,
                    fileCount: 1, skillFileBytes: 1, bodyTokensEstimate: 1, descriptionTokensEstimate: 1,
                    frontmatter: [:], disableModelInvocation: false, userInvocable: true, allowedTools: [],
                    model: nil, contextMode: nil, paths: [], scriptFiles: [], binaryFiles: [], isSymlink: false,
                    symlinkTarget: nil, isGitRepo: false, gitRemote: nil, hasHashManifest: false,
                    contentHash: "h", modified: nil, usageCount: 0, lastUsed: nil, enabledState: state,
                    issues: [], security: SecuritySummary())
    }

    /// `disable-model-invocation: true` in the skill's own front matter. `enabledState.isEnabled` is false for
    /// it, so the button read "Enable for Claude" — and pressing it wrote `skillOverrides`, backed up
    /// `settings.json`, reported success and left the skill exactly as restricted as before.
    @Test func frontMatterRestrictionIsNotOfferedAsAClaudeSwitch() {
        let s = skill(.restricted(reason: "manual /invoke only"))
        // The old rule, re-applied: the state alone decided the label.
        #expect(!s.enabledState.isEnabled)
        #expect((s.enabledState.isEnabled ? "Disable for Claude" : "Enable for Claude") == "Enable for Claude")

        guard case .unavailable(let reason) = s.claudeSwitchAction else {
            Issue.record("expected the Claude switch to be unavailable, got \(s.claudeSwitchAction)")
            return
        }
        #expect(reason == "manual /invoke only")
    }

    /// The states that switch really does own keep their buttons.
    @Test func theStatesTheSwitchOwnsKeepTheirButtons() {
        #expect(skill(.enabled).claudeSwitchAction == .disable)
        #expect(skill(.disabled(reason: "\(SkillScanner.claudeOverrideReasonPrefix): off")).claudeSwitchAction == .enable)
        #expect(skill(.restricted(reason: "\(SkillScanner.claudeOverrideReasonPrefix): name-only")).claudeSwitchAction == .enable)
        #expect(skill(.restricted(reason: "\(SkillScanner.claudeOverrideReasonPrefix): user-invocable-only")).claudeSwitchAction == .enable)
    }

    /// Every other way a skill can be held back is something `skillOverrides` cannot reach.
    @Test func theStatesItDoesNotOwnAreNamedRatherThanOffered() {
        for reason in ["folder renamed", "moved to skills-off",
                       "manual /invoke only", "model-invoked only"] {
            #expect(skill(.disabled(reason: reason)).claudeSwitchAction == .unavailable(reason))
            #expect(skill(.restricted(reason: reason)).claudeSwitchAction == .unavailable(reason))
        }
    }

    @Test func aCodexRestrictionDoesNotControlClaudesSwitch() {
        #expect(skill(.disabled(reason: "Codex skills.config enabled = false")).claudeSwitchAction == .disable)
    }

    /// The prefix the rule tests is the one the scanner writes, and not a second spelling of it.
    @Test func theReasonPrefixIsTheScannersOwn() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "herdway-sweep7-\(UUID().uuidString)")
        let dir = root.appending(path: "skills/lint-rules")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "---\nname: lint-rules\ndescription: d\n---\nbody\n".write(to: dir.appending(path: "SKILL.md"),
                                                                       atomically: true, encoding: .utf8)
        let claude = ClaudeConfig(home: root, userSettingsPath: root.appending(path: "settings.json").path,
                                  userSettings: ["skillOverrides": ["lint-rules": "off"]])
        let location = SkillLocation(url: root.appending(path: "skills"), scope: .user, owner: .claude,
                                     visibleTo: [.claude], projectPath: nil, pluginId: nil, disabledReason: nil)
        let scanned = SkillScanner.scan(location: location, claude: claude, codex: CodexConfig(home: root, configPath: root.appending(path: "config.toml").path, text: ""), lock: [:])
        let s = try #require(scanned.skills.first)
        #expect(s.claudeSwitchAction == .enable)
        #expect(s.enabledState.label.contains(SkillScanner.claudeOverrideReasonPrefix))
    }
}
