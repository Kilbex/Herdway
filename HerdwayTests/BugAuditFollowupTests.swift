import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct BugAuditFollowupTests {
    @Test func publishReviewReadsOptionValuesAndDryRuns() {
        func publishes(_ text: String) -> Bool {
            CommandReview.review(text, cwd: "/work/app", project: "/work/app", home: "/Users/fixture").contains { $0.kind == .publish }
        }
        for text in ["npm --registry https://registry.example publish", "pnpm --filter package publish",
                     "cargo +stable --color always publish", "uv --project app publish",
                     "npm --dry-run false publish", "npm publish --dry-run=false",
                     "npm --dry-run publish --no-dry-run"] {
            #expect(publishes(text), "\(text)")
        }
        for text in ["npm --registry https://registry.example publish --dry-run", "cargo publish --dry-run",
                     "npm --dry-run publish", "npm publish --dry-run=true", "npm publish --dry-run false --dry-run",
                     "npm --registry publish view package", "npm run publish"] {
            #expect(!publishes(text), "\(text)")
        }
        #expect(publishes("npm publish -- --dry-run"), "after -- it is an operand, not an option")
    }

    @Test func aFunctionsDirectoryChangesStayInsideItsBody() {
        func places(_ text: String) -> [CommandReview.Place] {
            CommandReview.review(text, cwd: "/work/app", project: "/work/app", home: "/Users/fixture")
                .first { $0.kind == .recursiveDelete }?.targets.map(\.place) ?? []
        }
        for header in ["function tidy", "tidy()", "function tidy()", "tidy ( )"] {
            #expect(places("\(header) {\n# } is a comment\ncd /tmp; rm -rf scratch; }; rm -rf build") == [.temporary, .insideProject])
        }
        #expect(places("tidy() { { { cd /tmp; }; }; rm -rf scratch; }; rm -rf build") == [.temporary, .insideProject])
        #expect(places("function tidy\n{ cd /tmp; }; rm -rf build") == [.insideProject])
        #expect(places("tidy() { case x in x) cd /tmp;; esac; }; rm -rf build") == [.insideProject])
        #expect(places("{ cd /tmp; }; rm -rf build") == [.temporary], "an ordinary brace group runs in the caller")
        #expect(places("tidy() { cd /tmp; }; tidy; rm -rf build") == [.unknown], "the review does not execute a called function")
    }

    @Test func aGlobOfTheCurrentDirectoryIsABroadDelete() throws {
        for target in [".", "./", "./*", "../*"] {
            let command = "rm -rf \(target)"
            let result = CommandReview.review(command, cwd: "/work/app", project: "/work/app", home: "/Users/fixture")
            #expect(result.first { $0.kind == .recursiveDelete }?.targets.first?.place == .broad)
            #expect(SecurityScanner.scan(text: command, file: "cleanup.sh", isCode: true).contains { $0.rule == "destructive.rm" })
        }
        #expect(!SecurityScanner.scan(text: "rm -rf ./build", file: "cleanup.sh", isCode: true).contains { $0.rule == "destructive.rm" })
    }

    @Test(arguments: [0, 1, 7, 8, 9, 16])
    func emptyArgumentsCannotExposeTheEnvironment(emptyCount: Int) throws {
        for pathLength in 8..<16 {
            let path = "/" + String(repeating: "x", count: pathLength - 1)
            let arguments = [String](repeating: "", count: emptyCount) + ["marker"]
            var argc = Int32(arguments.count)
            var bytes = withUnsafeBytes(of: &argc) { Array($0) }
            let pathBytes = Array(path.utf8) + [0]
            bytes += pathBytes + [UInt8](repeating: 0, count: (8 - pathBytes.count % 8) % 8)
            for argument in arguments + ["SYNTHETIC_ENV=private"] { bytes += Array(argument.utf8) + [0] }
            bytes += [UInt8](repeating: 0, count: 64)
            // A nonzero slice base exercises offsets independently of the buffer's allocation.
            let prefixed = [UInt8](repeating: 0, count: 3) + bytes
            let parsed = try #require(NativeProcessSampler.processArguments(in: prefixed.dropFirst(3)))
            #expect(parsed.execPath == path)
            #expect(parsed.argv == arguments)
        }
    }

    @Test func shareBoundsDistinguishNoneAllAndSmallContributions() {
        #expect(LatencyBreakdown.shareText(0) == "0%")
        #expect(LatencyBreakdown.shareText(0.0001) == "under 1%")
        #expect(LatencyBreakdown.shareText(0.5) == "50%")
        #expect(LatencyBreakdown.shareText(0.9999) == "over 99%")
        #expect(LatencyBreakdown.shareText(1) == "100%")
    }

    @Test func aStdioLaunchFailureNamesTheExecutableStage() async throws {
        let executable = TestSandbox.tempDirectory("bad-interpreter").appending(path: "server")
        try "#!/fixture/no-such-interpreter\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let server = MCPScanner.record(name: "fixture", fields: MCPFields(json: ["command": executable.path]),
                                       agent: .claude, scope: .user, projectPath: nil, pluginId: nil,
                                       sourceFile: "/fixture/config", enabled: true, enabledReason: nil)
        let environment = ["PATH": "/usr/bin:/bin"]
        #expect(MCPDiagnosis.inspect(server, environment: environment).permitsCheck)
        let result = await MCPBench.run(server, timeout: 2, environment: environment)
        #expect(!result.ok)
        #expect(result.failedStage == .executable)
    }

    @Test func lineEndingConversionsAreVisibleInTheWritePreview() {
        for (before, after) in [("a\r\nb\r\n", "a\nb\n"), ("a\nb\n", "a\r\nb\r\n"),
                                ("a\r\nb\n", "a\nb\n")] {
            let diff = LineDiff.between(before, after)
            #expect(!diff.isEmpty)
            #expect(diff.added == diff.removed)
            #expect(diff.added == (before == "a\r\nb\n" ? 1 : 2))
        }
    }

    @Test func unicodeNormalizationChangesAreVisibleInTheWritePreview() {
        let before = "name = \"caf\u{00E9}\"\n"
        let after = "name = \"cafe\u{0301}\"\n"
        #expect(before == after) // Swift's text equality hides the byte change.
        let diff = LineDiff.between(before, after)
        #expect(diff.added == 1 && diff.removed == 1)
    }

    @Test func aCopilotReadIsRetriedAfterPermissionsRecover() throws {
        let file = TestSandbox.tempDirectory("copilot-read-retry").appending(path: "events.jsonl")
        try #"{"type":"assistant.message","data":{"model":"gpt-5","outputTokens":42}}"#
            .write(to: file, atomically: true, encoding: .utf8)
        let fingerprint = SessionIndexer.fingerprint(file)
        let memo = CopilotEventLogMemo()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        #expect(memo.log(at: file) == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(SessionIndexer.fingerprint(file) == fingerprint)
        #expect(memo.log(at: file)?.runs.first?.messageOutput == 42)
    }

    @Test func aPromptWithoutABilledResponseIsStillAConversation() {
        var record = ActivityFixtures.record("limited", at: Date(), empty: true)
        record.userMessages = 1
        record.firstPrompt = "Please help with this task"
        #expect(!record.isEmptyRun)
        #expect(RecentSessions.select(from: [record]).map(\.id) == [record.id])
        #expect(SessionsView.rows([record], search: "", agent: nil, hideChildRuns: true, sortOrder: []).count == 1)
    }

    @Test func aDatabaseBackedCodexRolloutIsNotOfferedForRawDeletion() async throws {
        var record = ActivityFixtures.record("huge", agent: .codex, at: Date())
        record.transcriptPath = "/fixture/.codex/archived_sessions/rollout.jsonl"
        record.transcriptBytes = 300_000_000
        var index = SessionIndex()
        index.sessions = [record]
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: index,
                                                     forecasts: [:], bench: [:], disk: DiskReport())
        let finding = try #require(findings.first { $0.id == "transcript.huge.\(record.id)" })
        #expect(!finding.fixes.contains { $0.destructive })
    }

    @Test func pluginHookCountsMatchTheHooksThatTheInventoryLists() throws {
        let root = TestSandbox.tempDirectory("hook-count")
        try FileManager.default.createDirectory(at: root.appending(path: "hooks"), withIntermediateDirectories: true)
        try #"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"echo one"},{"type":"command","command":"echo two"},{"type":"command","command":"echo three"}]},{"hooks":[]}],"Stop":[{"type":"command","command":"echo done"}]}}"#
            .write(to: root.appending(path: "hooks/hooks.json"), atomically: true, encoding: .utf8)
        #expect(PluginScanner.componentCounts(root).hooks == 4)
    }

    @Test func aSyncedSkillUsesItsQualifiedOverrideKey() {
        #expect(SkillScanner.claudeOverrideKey(name: "anthropic-skills:xlsx", directoryName: "xlsx", pluginId: nil)
                == "anthropic-skills:xlsx")
        #expect(SkillScanner.claudeOverrideKey(name: "Displayed name", directoryName: "xlsx", pluginId: nil) == "xlsx")
    }

    @Test func syncedAndPersonalSkillOverridesRemainIndependent() throws {
        let home = TestSandbox.tempDirectory("synced-overrides")
        let folder = home.appending(path: "skills/synced/org_account/xlsx")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "---\nname: xlsx\ndescription: Read spreadsheets\n---\nInstructions.\n"
            .write(to: folder.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        let location = SkillLocation(url: home.appending(path: "skills"), scope: .user, owner: .claude,
                                     visibleTo: [.claude], projectPath: nil, pluginId: nil, disabledReason: nil)
        for key in ["xlsx", "anthropic-skills:xlsx"] {
            let config = ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path,
                                      userSettings: ["skillOverrides": [key: "off"]])
            let result = SkillScanner.scan(location: location, claude: config, codex: CodexConfig(), lock: [:])
            let skill = try #require(result.skills.first)
            #expect(skill.name == "anthropic-skills:xlsx")
            #expect(skill.configuration(for: .claude).availability == (key == "xlsx" ? .available : .disabled))
            #expect(skill.claudeOverrideKey == "anthropic-skills:xlsx")
        }
    }

    @Test func aBareCarriageReturnAndAnEmptyFileHaveAccurateDiffs() {
        let diff = LineDiff.between("a\rb\r", "a\nb\n")
        #expect(diff.added == 2 && diff.removed == 2)
        #expect(diff.hunks.flatMap(\.lines).filter { $0.op == .remove }.allSatisfy { $0.endingNote == "\\ CR line ending" })
        #expect(LineDiff.between("", "").isEmpty)
        #expect(LineDiff.between("", "\r\n").added == 1)
    }

    @Test func aCanonicalTextChangeIsAppliedAsTheExactPreviewedBytes() async throws {
        let file = TestSandbox.tempDirectory("exact-write").appending(path: "note.txt")
        let before = "caf\u{00E9}\n", after = "cafe\u{0301}\n"
        try Data(before.utf8).write(to: file)
        let plan = try FixPlanner.plan(FixAction(label: "Change text", kind: .writeFile(path: file.path, contents: after)), finding: nil)
        #expect(!plan.changesNothing)
        #expect(!plan.files[0].diff.isEmpty)
        try await FixPlanner.commit(plan)
        #expect(try Data(contentsOf: file) == Data(after.utf8))
    }

    @Test func aRawFilePreviewRetainsTheByteOrderMarkInItsBeforeImage() throws {
        let file = TestSandbox.tempDirectory("bom-preview").appending(path: "note.txt")
        let bytes = Data("\u{FEFF}hello\n".utf8)
        try bytes.write(to: file)
        let plan = try FixPlanner.plan(FixAction(label: "Change text", kind: .writeFile(path: file.path, contents: "hello\n")), finding: nil)
        let before = try #require(plan.files.first?.before)
        #expect(Data(before.utf8) == bytes)
        #expect(!plan.changesNothing)
        #expect(!plan.files[0].diff.isEmpty)
    }

    @Test func titleSearchAlsoFiltersChipCounts() {
        var one = ActivityFixtures.record("one", at: Date())
        var two = ActivityFixtures.record("two", at: Date())
        one.title = "Café planning"
        two.title = "Other work"
        let chip = SessionChip.allCases[0]
        let counts = SessionsView.chipCounts([one, two], agent: nil, project: nil, day: nil, listed: nil,
                                             matches: [chip: [one.id, two.id]], search: "cafe")
        #expect(counts[chip] == 1)
    }

    @Test func claudeStatisticsCanBeReadFromTheConfiguredDirectory() throws {
        let root = TestSandbox.tempDirectory("relocated-stats")
        try #"{"totalSessions":7,"lastComputedDate":"2026-10-19"}"#
            .write(to: root.appending(path: "stats-cache.json"), atomically: true, encoding: .utf8)
        #expect(ClaudeStats.read(configDirectory: root)?.totalSessions == 7)
    }

    @Test func aWideInlineTableIsReadWithoutQuadraticConflictChecks() {
        let text = "settings = {" + (0..<12_000).map { "k\($0) = \($0)" }.joined(separator: ",") + "}"
        let start = Date()
        let doc = TOMLParser.parse(text)
        #expect(doc.error == nil)
        #expect(doc["settings"]?.table?.count == 12_000)
        #expect(doc["settings"]?["k11999"]?.int == 11_999)
        // The original Debug parser took 15 seconds on this machine for this 146 KB configuration.
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func tableMutationKeepsEarlierArrayElementsAndReportsConflicts() {
        let text = """
        [[servers]]
        name = "first"
        [servers.env]
        A = "one"
        B = "two"
        [[servers]]
        name = "second"
        [servers.env]
        C = "three"
        """
        let doc = TOMLParser.parse(text)
        #expect(doc.error == nil)
        #expect(doc["servers"]?.array?.count == 2)
        #expect(doc["servers"]?.array?.first?["env"]?["A"]?.string == "one")
        #expect(doc["servers"]?.array?.last?["env"]?["C"]?.string == "three")
        for text in ["x = { a.b = 1, a = 2 }", "x = { a = 1, a.b = 2 }", "a = 1\na.b = 2"] {
            #expect(TOMLParser.parse(text).error != nil)
        }
    }
}

@Suite(.sandboxedWrites)
struct CodexModelAttributionAuditTests {
    private func counter(input: Int, cached: Int = 0, output: Int, lastInput: Int, lastCached: Int = 0, lastOutput: Int) -> String {
        """
        {"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(input),"cached_input_tokens":\(cached),"output_tokens":\(output),"total_tokens":\(input + output)},"last_token_usage":{"input_tokens":\(lastInput),"cached_input_tokens":\(lastCached),"output_tokens":\(lastOutput)}}}}
        """
    }

    private func read(_ lines: [String], metadata: String? = nil, finalModel: String = "gpt-5-mini") throws -> SessionRecord {
        let file = TestSandbox.tempDirectory("model-attribution").appending(path: "rollout.jsonl")
        let meta = metadata ?? #"{"type":"session_meta","payload":{"id":"model-test","timestamp":"2026-10-19T12:00:00Z","cwd":"/work/app"}}"#
        try ([meta] + lines).joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let thread = CodexSessions.Thread(id: "model-test", rolloutPath: file.path, createdAt: Date(), updatedAt: Date(),
                                          cwd: "/work/app", title: "Switch models", tokensUsed: 0, model: finalModel,
                                          gitBranch: nil, cliVersion: nil, firstUserMessage: "", archived: false,
                                          isSubagent: false, source: "cli")
        return try #require(CodexSessions.indexed(thread, readInFull: true).record)
    }

    private func price(_ model: String, input: Int, cached: Int = 0, output: Int) throws -> Double {
        try #require(Pricing.cost(model: model, input: input, output: output, cacheRead: cached, cacheWrite5m: 0, cacheWrite1h: 0))
    }

    @Test func aModelSwitchDoesNotRepriceEarlierRequests() throws {
        let first = counter(input: 1000, cached: 200, output: 100, lastInput: 1000, lastCached: 200, lastOutput: 100)
        let second = counter(input: 3000, cached: 700, output: 300, lastInput: 2000, lastCached: 500, lastOutput: 200)
        let record = try read([
            #"{"type":"turn_context","payload":{"model":"gpt-5"}}"#, first,
            #"{"type":"turn_context","payload":{"model":"gpt-5-mini"}}"#, second, second
        ])
        let expected = try price("gpt-5", input: 800, cached: 200, output: 100)
            + price("gpt-5-mini", input: 1500, cached: 500, output: 200)
        #expect(abs(try #require(record.costEstimate) - expected) < 1e-10)
        #expect(Set(record.models) == ["gpt-5", "gpt-5-mini"])
        #expect(record.usage == TokenUsage(input: 2300, output: 300, cacheRead: 700))
    }

    @Test func fastRequestsAndCounterRestartsKeepTheirOwnModels() throws {
        let record = try read([
            #"{"type":"turn_context","payload":{"model":"gpt-5"}}"#,
            #"{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"service_tier":"priority"}}}"#,
            counter(input: 1000, output: 100, lastInput: 1000, lastOutput: 100),
            #"{"type":"turn_context","payload":{"model":"gpt-5-mini"}}"#,
            #"{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"service_tier":"default"}}}"#,
            counter(input: 500, output: 50, lastInput: 500, lastOutput: 50)
        ])
        let expected = try 2 * price("gpt-5", input: 1000, output: 100) + price("gpt-5-mini", input: 500, output: 50)
        #expect(abs(try #require(record.costEstimate) - expected) < 1e-10)
        #expect(record.usage == TokenUsage(input: 1500, output: 150))
        #expect(record.fastTierRequests == 1)
    }

    @Test func anUnknownEarlierModelLeavesTheSessionUnpriced() throws {
        let record = try read([
            #"{"type":"turn_context","payload":{"model":"unknown-fixture-model"}}"#,
            counter(input: 1000, output: 100, lastInput: 1000, lastOutput: 100),
            #"{"type":"turn_context","payload":{"model":"gpt-5-mini"}}"#,
            counter(input: 1500, output: 150, lastInput: 500, lastOutput: 50)
        ])
        #expect(record.costEstimate == nil)
        #expect(record.models.contains("unknown-fixture-model"))
    }

    @Test func aCompactionIsPricedAtTheModelItRanOn() throws {
        let record = try read([
            #"{"type":"turn_context","payload":{"model":"gpt-5"}}"#,
            counter(input: 1000, output: 100, lastInput: 1000, lastOutput: 100),
            #"{"type":"compacted","payload":{"compaction_response_id":"compact","latest_token_usage_record":{"response_id":"compact","usage":{"input_tokens":200,"output_tokens":20}}}}"#,
            #"{"type":"turn_context","payload":{"model":"gpt-5-mini"}}"#,
            counter(input: 1500, output: 150, lastInput: 500, lastOutput: 50)
        ])
        let expected = try price("gpt-5", input: 1200, output: 120) + price("gpt-5-mini", input: 500, output: 50)
        #expect(abs(try #require(record.costEstimate) - expected) < 1e-10)
        #expect(record.compactionUsage == TokenUsage(input: 200, output: 20))
    }

    @Test(arguments: [true, false])
    func aForkPricesOnlyItsOwnModels(copied: Bool) throws {
        func at(_ time: String, _ line: String) -> String {
            "{\"timestamp\":\"\(time)\"," + line.dropFirst()
        }
        var lines: [String] = []
        if copied {
            lines += [
                #"{"type":"turn_context","payload":{"model":"unknown-parent-model"}}"#,
                at("2026-10-19T12:00:00.200Z", counter(input: 1000, output: 100, lastInput: 1000, lastOutput: 100))
            ]
        }
        lines += [
            at("2026-10-19T12:00:05Z", #"{"type":"turn_context","payload":{"model":"gpt-5-mini"}}"#),
            at("2026-10-19T12:00:06Z", counter(input: 1500, output: 150, lastInput: 500, lastOutput: 50)),
            at("2026-10-19T12:00:07Z", #"{"type":"turn_context","payload":{"model":"gpt-5"}}"#),
            at("2026-10-19T12:00:08Z", counter(input: 1800, output: 180, lastInput: 300, lastOutput: 30))
        ]
        let record = try read(lines, metadata: #"{"type":"session_meta","payload":{"id":"model-test","forked_from_id":"parent","timestamp":"2026-10-19T12:00:00Z","cwd":"/work/app"}}"#)
        let expected = try price("gpt-5-mini", input: 500, output: 50) + price("gpt-5", input: 300, output: 30)
        #expect(abs(try #require(record.costEstimate) - expected) < 1e-10)
        #expect(record.usage == TokenUsage(input: 800, output: 80))
        #expect(!record.models.contains("unknown-parent-model"))
    }

    @Test func inconsistentModelCountersDoNotInventAPrice() throws {
        let record = try read([
            #"{"type":"turn_context","payload":{"model":"gpt-5"}}"#,
            counter(input: 1000, cached: 900, output: 100, lastInput: 1000, lastCached: 900, lastOutput: 100),
            #"{"type":"turn_context","payload":{"model":"gpt-5-mini"}}"#,
            counter(input: 1100, output: 150, lastInput: 100, lastOutput: 50)
        ])
        #expect(record.costEstimate == nil)
    }

    @Test func anUnpricedEmptySessionRemainsUnpriced() throws {
        let record = try read([counter(input: 0, output: 0, lastInput: 0, lastOutput: 0)], finalModel: "unknown-model")
        #expect(record.costEstimate == nil)
    }

    @Test(arguments: [true, false], [true, false])
    func aChildDoesNotUseItsParentsDatabasePrompt(readInFull: Bool, completedItem: Bool) throws {
        let file = TestSandbox.tempDirectory("child-inherited-title").appending(path: "rollout.jsonl")
        let lines = [
            #"{"type":"session_meta","payload":{"id":"child","parent_thread_id":"parent","timestamp":"2026-10-19T12:00:00Z","cwd":"/work/app"}}"#,
            #"{"timestamp":"2026-10-19T12:00:00.100Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Parent request"}]}}"#,
            #"{"timestamp":"2026-10-19T12:00:02.300Z","type":"inter_agent_communication_metadata","payload":{}}"#,
            completedItem
                ? #"{"timestamp":"2026-10-19T12:00:03Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"text","text":"Child task"}]}}}"#
                : #"{"timestamp":"2026-10-19T12:00:03Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Child task"}]}}"#
        ]
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        var thread = CodexSessions.Thread(id: "child", rolloutPath: file.path, createdAt: Date(), updatedAt: Date(),
                                          cwd: "/work/app", title: "Parent request", tokensUsed: 0, model: "gpt-5-mini",
                                          gitBranch: nil, cliVersion: nil, firstUserMessage: "Parent request",
                                          archived: false, isSubagent: false, source: "cli")
        thread.preview = "Parent request"
        thread.agentRole = "reviewer"
        thread.agentNickname = "Ada"
        let record = try #require(CodexSessions.indexed(thread, readInFull: readInFull).record)
        #expect(record.isChild)
        #expect(record.firstPrompt == (readInFull ? "Child task" : ""))
        #expect(record.title == (readInFull ? "Child task" : "reviewer · Ada"))
        thread.name = "Named child"
        #expect(CodexSessions.indexed(thread, readInFull: readInFull).record?.title == "Named child")
    }
}

@MainActor
@Suite(.sandboxedWrites)
struct LiveDoctorAuditTests {
    @Test func quotaPollsAddUpdateAndRemoveDoctorFindings() async throws {
        let domain = "herdway.tests.live-doctor.\(UUID().uuidString)"
        let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = Preferences(defaults: defaults)
        preferences.notifyQuota = false
        let model = AppModel(preferences: preferences)
        let now = Date()
        func reading(_ used: Double) -> QuotaSnapshot {
            QuotaSnapshot(windows: [QuotaWindow(agent: .claude, label: "5-hour", usedPercent: used,
                resetsAt: now.addingTimeInterval(3600), windowSeconds: 18000, fetchedAt: now, plan: nil,
                source: "fixture", note: nil, key: "five_hour", isActive: true)], readAt: now)
        }
        await model.applyQuota(reading(90))
        #expect(model.findings.contains { $0.id.hasPrefix("quota.") && $0.title.contains("90%") })
        await model.applyQuota(reading(95))
        #expect(model.findings.contains { $0.id.hasPrefix("quota.") && $0.title.contains("95%") })
        await model.applyQuota(reading(20))
        #expect(!model.findings.contains { $0.id.hasPrefix("quota.") })
    }

    @Test func refreshedGitFactsRemoveAnObsoleteDoctorFinding() async throws {
        let model = FinderFixtures.model(finder: RecordingFinder())
        let session = HandoffFixtures.session(now: Date())
        model.sessions.sessions = [session]
        model.git = HandoffFixtures.snapshot(["\(HandoffFixtures.project)/Sources/Index.swift": .modified], at: Date())
        model.rebuildCoverage()
        await model.refreshLiveFindings()
        #expect(model.findings.contains { $0.id.hasPrefix(DoctorFinding.uncommittedEditsPrefix) })
        model.git = HandoffFixtures.snapshot(["\(HandoffFixtures.project)/Sources/Index.swift": .clean], at: Date())
        model.rebuildEditFacts()
        await model.refreshLiveFindings()
        #expect(!model.findings.contains { $0.id.hasPrefix(DoctorFinding.uncommittedEditsPrefix) })
    }
}
