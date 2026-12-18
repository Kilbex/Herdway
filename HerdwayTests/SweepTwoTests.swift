import Testing
import Foundation
@testable import Herdway

/// Regressions for the second bug sweep (2026-09-06, evening). As before, each test states the shape of the
/// input that was mishandled rather than a synthetic minimum.

// MARK: - YAML front matter

@Suite(.sandboxedWrites)
struct FrontMatterSweepTests {
    private func parse(_ text: String) throws -> [String: YAMLValue] { try MiniYAML(text: text).parseDocument() }

    /// `tools:` followed by a sequence at the same indentation is valid YAML and a common hand-written
    /// style. It used to yield `tools: null` and silently drop every key after it.
    @Test func zeroIndentedSequenceUnderAKey() throws {
        let m = try parse("tools:\n- Read\n- Grep\nmodel: opus")
        #expect(m["tools"]?.stringList == ["Read", "Grep"])
        #expect(m["model"]?.stringValue == "opus")
    }

    /// A plain scalar that continues on a more-indented line is one string, as js-yaml (which Claude Code
    /// uses) reads it. It used to be "unexpected indentation", which marked the sub-agent invalid.
    @Test func plainScalarContinuationLines() throws {
        let m = try parse("description: This is long\n  and continues here\nmodel: opus")
        #expect(m["description"]?.stringValue == "This is long and continues here")
        #expect(m["model"]?.stringValue == "opus")
        let list = try parse("list:\n  - one\n    two\n  - three")
        #expect(list["list"]?.stringList == ["one two", "three"])
    }

    @Test func blockScalarAsAListItem() throws {
        let m = try parse("items:\n  - |\n    text\n    more\n  - b\nx: 1")
        #expect(m["items"]?.stringList == ["text\nmore\n", "b"])
        #expect(m["x"]?.intValue == 1)
    }

    /// An apostrophe inside a flow-list word is part of the word, not a quote opener.
    @Test func apostropheInsideAFlowListWord() throws {
        let m = try parse("tools: [don't, x]\nmodel: opus")
        #expect(m["tools"]?.stringList == ["don't", "x"])
        #expect(m["model"]?.stringValue == "opus")
    }

    @Test func hugeNumbersDoNotTrap() {
        #expect(YAMLValue.number(1e30).intValue == nil)
        #expect(YAMLValue.number(.infinity).intValue == nil)
        #expect(TOMLValue.double(1e30).int == nil)
        #expect(TOMLValue.double(.nan).int == nil)
        #expect(["n": 1e30 as Any].int("n") == nil)
        #expect(Format.usd(.nan) == "—")
    }
}

// MARK: - TOML

@Suite(.sandboxedWrites)
struct TOMLSweepTests {
    @Test func negativeExponentIsAFloatNotADate() {
        let d = TOMLParser.parse("a = 1e-5\nb = 2\nc = 1979-05-27T07:32:00Z")
        #expect(d.error == nil)
        #expect(d["a"]?.double == 1e-5)
        #expect(d["b"]?.int == 2)
        #expect(d["c"]?.string == "1979-05-27T07:32:00Z")
    }

    @Test func byteOrderMarkIsSkipped() {
        let d = TOMLParser.parse("\u{FEFF}a = 1")
        #expect(d.error == nil && d["a"]?.int == 1)
    }

    /// Herdway's parser merges a redefined table; Codex's rejects the file. The parser records it so the
    /// editor can refuse.
    @Test func redefinedTablesAreRecorded() {
        #expect(TOMLParser.parse("[mcp_servers]\nfoo = { command = \"x\" }\n[mcp_servers.foo]\nenabled = false").redefinedTables == ["mcp_servers.foo"])
        #expect(TOMLParser.parse("[a]\nx = 1\n[a]\ny = 2").redefinedTables == ["a"])
        #expect(TOMLParser.parse("[fruit]\napple.color = \"red\"\n[fruit.apple]\ntexture = 1").redefinedTables == ["fruit.apple"])
        // Legal shapes: a super-table after its sub-table, sub-tables, arrays of tables.
        #expect(TOMLParser.parse("[a.b]\nx = 1\n[a]\ny = 2").redefinedTables.isEmpty)
        #expect(TOMLParser.parse("[m.x]\ncommand = \"y\"\n[m.x.env]\nA = \"1\"\n[[s.c]]\np = \"a\"\n[[s.c]]\np = \"b\"").redefinedTables.isEmpty)
    }

    @Test func editorRefusesToRedefineAnInlineServer() throws {
        let dir = TestSandbox.tempDirectory("toml-inline")
        let f = dir.appending(path: "config.toml").path
        let original = "[mcp_servers]\nslow = { command = \"npx\", args = [\"-y\", \"x\"] }\n"
        try original.write(toFile: f, atomically: true, encoding: .utf8)
        try CodexConfigEditor.$scopedConfigPath.withValue(f) {
            #expect(throws: (any Error).self) { try CodexConfigEditor.setMCPEnabled(name: "slow", enabled: false) }
            #expect(try String(contentsOfFile: f, encoding: .utf8) == original)
            // A dotted-key definition is refused the same way.
            try "mcp_servers.slow.command = \"npx\"\n".write(toFile: f, atomically: true, encoding: .utf8)
            #expect(throws: (any Error).self) { try CodexConfigEditor.set(table: "mcp_servers.slow", key: "startup_timeout_sec", literal: "30") }
        }
    }
}

// MARK: - Claude settings editor

@Suite(.sandboxedWrites)
struct ClaudeSettingsSweepTests {
    @Test func commentsAreNotSilentlyDropped() throws {
        let dir = TestSandbox.tempDirectory("settings-comments")
        let f = dir.appending(path: "settings.json").path
        let original = "{\n  // why this hook exists\n  \"model\": \"claude-opus-5\"\n}\n"
        try original.write(toFile: f, atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) { try ClaudeSettingsEditor.set(file: f, key: "x", jsonValue: "1") }
        #expect(try String(contentsOfFile: f, encoding: .utf8) == original)
        // A URL inside a string is not a comment.
        try "{\n  \"docs\": \"https://example.com/x\"\n}\n".write(toFile: f, atomically: true, encoding: .utf8)
        try ClaudeSettingsEditor.set(file: f, key: "x", jsonValue: "1")
        #expect(JSONC.object(at: URL(fileURLWithPath: f))?.string("docs") == "https://example.com/x")
    }

    @Test func anEmptyFileIsAnEmptyObject() throws {
        let dir = TestSandbox.tempDirectory("settings-empty")
        let f = dir.appending(path: "settings.json").path
        try "".write(toFile: f, atomically: true, encoding: .utf8)
        try ClaudeSettingsEditor.set(file: f, key: "x", jsonValue: "1")
        #expect(JSONC.object(at: URL(fileURLWithPath: f))?.int("x") == 1)
    }
}

// MARK: - Doctor fixes

@Suite(.sandboxedWrites)
struct DoctorFixTargetTests {
    private func instr(_ path: String, kind: InstructionKind, project: String?, loadedBy: Set<AgentKind>, body: String) throws -> InstructionFileRecord {
        try body.write(toFile: path, atomically: true, encoding: .utf8)
        return try #require(InstructionScanner.record(URL(fileURLWithPath: path), kind: kind, loadedBy: loadedBy, projectPath: project))
    }

    /// The user-level pair lives in two folders. A bare `@AGENTS.md` written into ~/.claude/CLAUDE.md
    /// pointed at ~/.claude/AGENTS.md, which does not exist: the fix replaced the user's global
    /// instructions with a dangling import.
    @Test func userLevelBridgeImportsTheFileWhereItIs() throws {
        let dir = TestSandbox.tempDirectory("drift")
        let claudeDir = dir.appending(path: ".claude"), codexDir = dir.appending(path: ".codex")
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        let c = try instr(claudeDir.appending(path: "CLAUDE.md").path, kind: .userClaudeMd, project: nil, loadedBy: [.claude], body: "# one\nrule a\n")
        let a = try instr(codexDir.appending(path: "AGENTS.md").path, kind: .agentsMd, project: nil, loadedBy: [.codex], body: "# two\nrule b\n")
        let findings = DoctorEngine.driftFindings(files: [c, a])
        let bridge = try #require(findings.first?.fixes.first { $0.label.hasPrefix("Bridge") })
        guard case .writeFile(let path, let contents) = bridge.kind else { Issue.record("not a writeFile fix"); return }
        #expect(path == c.path)
        #expect(contents == "@\(FS.abbreviate(a.path))\n")
        #expect(!contents.hasPrefix("@AGENTS.md"))

        // Same folder: the bare relative import is right.
        let proj = dir.appending(path: "proj")
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        let pc = try instr(proj.appending(path: "CLAUDE.md").path, kind: .claudeMd, project: proj.path, loadedBy: [.claude], body: "x\n")
        let pa = try instr(proj.appending(path: "AGENTS.md").path, kind: .agentsMd, project: proj.path, loadedBy: [.codex], body: "y\n")
        let pf = try #require(DoctorEngine.driftFindings(files: [pc, pa]).first?.fixes.first { $0.label.hasPrefix("Bridge") })
        guard case .writeFile(_, let pcontents) = pf.kind else { Issue.record("not a writeFile fix"); return }
        #expect(pcontents == "@AGENTS.md\n")
    }

    private func server(_ name: String, agent: AgentKind, scope: ConfigScope, project: String?, source: String) -> MCPServerRecord {
        MCPServerRecord(agent: agent, scope: scope, projectPath: project, pluginId: scope == .plugin ? "p@m" : nil, name: name, transport: .stdio, command: "x", args: [], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [], enabled: true, enabledReason: nil, sourceFile: source, startupTimeoutSec: nil, toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: "/usr/bin/x", commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    /// A slow server in a project's own `.codex/config.toml` must not get a fix that writes the user file:
    /// the editor only knows `~/.codex/config.toml`, and would have created a command-less table there.
    @Test func codexTimeoutFixIsOfferedForUserScopeOnly() async {
        var inv = Inventory()
        inv.mcpServers = [server("proj", agent: .codex, scope: .project, project: "/tmp/p", source: "/tmp/p/.codex/config.toml"),
                          server("user", agent: .codex, scope: .user, project: nil, source: "/x/config.toml"),
                          server("plug", agent: .claude, scope: .plugin, project: nil, source: "/x/plugins/p/.mcp.json")]
        // Past Codex's 30 s default (openai/codex#16080); 25 s was past the 10 s it used to be.
        let slow = MCPBenchResult(serverId: "", date: Date(), ok: true, error: nil, initializeMs: 45_000, toolsListMs: 10, totalMs: 45_010, toolCount: 1,
                                  resourceCount: 0, promptCount: 0, schemaBytes: 10, schemaTokensEstimate: 10, serverName: nil, serverVersion: nil,
                                  protocolVersion: nil, tools: [], stderrTail: "", resolvedCommand: nil)
        var bench: [String: MCPBenchResult] = [:]
        for s in inv.mcpServers { bench[s.id] = slow }
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: bench, disk: DiskReport(), environment: [:])
        func fixes(_ name: String) -> [FixAction] { findings.filter { $0.id.hasPrefix("mcp.bench") && $0.title.contains("\(name) (") }.flatMap(\.fixes) }
        #expect(!fixes("proj").contains { if case .codexSetKey = $0.kind { return true }; return false })
        #expect(fixes("user").contains { if case .codexSetKey(let t, _, _) = $0.kind { return t == "mcp_servers.user" }; return false })
        // A plugin's server has no `disabledMcpjsonServers` switch; that key does not reach it.
        #expect(!fixes("plug").contains { if case .claudeMCPDisabled = $0.kind { return true }; return false })
    }
}

// MARK: - Hooks

@Suite(.sandboxedWrites)
struct HookPathSweepTests {
    /// Claude Code runs hooks with the project as the working directory, so `.claude/hooks/x.sh` is relative
    /// to the project, not to the settings file's own folder.
    @Test func relativeHookPathsResolveAgainstTheProject() throws {
        let proj = TestSandbox.tempDirectory("hook-rel")
        let hooks = proj.appending(path: ".claude/hooks")
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        let script = hooks.appending(path: "format.sh")
        try "#!/bin/bash\necho hi\n".write(to: script, atomically: true, encoding: .utf8)
        let (_, path, direct) = HookScanner.analyze(command: ".claude/hooks/format.sh", projectPath: proj.path, pluginId: nil, file: proj.appending(path: ".claude/settings.json").path)
        #expect(path == script.path)
        #expect(direct)
        // In user settings the project is unknown: not resolvable, not "missing".
        let (_, unknown, _) = HookScanner.analyze(command: "$CLAUDE_PROJECT_DIR/.claude/hooks/format.sh", projectPath: nil, pluginId: nil, file: "/x/settings.json")
        #expect(unknown == nil)
    }

    @Test func pluginRootIsExpanded() throws {
        let plugin = TestSandbox.tempDirectory("hook-plugin")
        try FileManager.default.createDirectory(at: plugin.appending(path: "hooks"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plugin.appending(path: "scripts"), withIntermediateDirectories: true)
        let script = plugin.appending(path: "scripts/check.sh")
        try "#!/bin/sh\n".write(to: script, atomically: true, encoding: .utf8)
        let (_, path, _) = HookScanner.analyze(command: "${CLAUDE_PLUGIN_ROOT}/scripts/check.sh", projectPath: nil, pluginId: "p@m", file: plugin.appending(path: "hooks/hooks.json").path)
        #expect(path == script.path)
    }

    /// A shebang names an interpreter; it does not remove the need for the execute bit when the script is
    /// the command itself.
    @Test func aNonExecutableScriptRunByPathIsReported() throws {
        let dir = TestSandbox.tempDirectory("hook-exec")
        let script = dir.appending(path: "lint.sh")
        try "#!/bin/bash\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: script.path)
        let hooks = HookScanner.parseClaudeStyle(["PreToolUse": [["matcher": "", "hooks": [["type": "command", "command": script.path]]]]],
                                                 source: .init(file: dir.appending(path: "settings.json").path, agent: .claude, scope: .user, projectPath: nil, pluginId: nil))
        let h = try #require(hooks.first)
        #expect(h.interpreter == "bash")
        #expect(h.scriptExecutable == false)
        #expect(h.issues.contains { $0.contains("not executable") })
        // Handed to an interpreter, the bit does not matter.
        let viaInterp = HookScanner.parseClaudeStyle(["PreToolUse": [["matcher": "", "hooks": [["type": "command", "command": "bash \(script.path)"]]]]],
                                                     source: .init(file: dir.appending(path: "settings.json").path, agent: .claude, scope: .user, projectPath: nil, pluginId: nil))
        #expect(!(viaInterp.first?.issues.contains { $0.contains("not executable") } ?? true))
    }
}

// MARK: - Codex sessions

@Suite(.sandboxedWrites)
struct CodexSweepTests {
    private func thread(_ f: URL, id: String) -> CodexSessions.Thread {
        CodexSessions.Thread(id: id, rolloutPath: f.path, createdAt: Date(), updatedAt: Date(), cwd: "/tmp/p", title: "t", tokensUsed: 0, model: nil,
                             gitBranch: nil, cliVersion: "0.153.1", firstUserMessage: "", archived: false, isSubagent: false, source: "cli")
    }

    private func tokenCount(_ ts: String, input: Int?, output: Int = 0) -> String {
        let info = input.map { "{\"total_token_usage\":{\"input_tokens\":\($0),\"cached_input_tokens\":0,\"output_tokens\":\(output),\"reasoning_output_tokens\":0},\"last_token_usage\":{\"input_tokens\":\($0)},\"model_context_window\":400000}" } ?? "null"
        return "{\"timestamp\":\"\(ts)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":\(info),\"rate_limits\":{\"limit_id\":\"codex\"}}}"
    }

    /// A rate-limit refresh is also a `token_count`, with `info: null`. One at the head of a legacy-mode child
    /// used to end the replay scan at once, leaving the whole replayed parent history charged to the child
    /// (11 threads, ≈285M input tokens on this Mac).
    @Test func nullInfoCountersDoNotEndTheReplayPrefix() throws {
        let dir = TestSandbox.tempDirectory("codex-replay")
        let f = dir.appending(path: "rollout-2026-09-05T10-00-00-child.jsonl")
        let lines = [
            #"{"timestamp":"2026-09-05T14:00:00.000Z","type":"session_meta","payload":{"id":"child","parent_thread_id":"parent","cwd":"/tmp/p","timestamp":"2026-09-05T14:00:00.000Z"}}"#,
            tokenCount("2026-09-05T14:00:00.100Z", input: nil),
            tokenCount("2026-09-05T14:00:00.200Z", input: 45_000_000),
            tokenCount("2026-09-05T14:00:00.300Z", input: 45_420_620),
            tokenCount("2026-09-05T14:30:00.000Z", input: 49_191_436, output: 1000),
            tokenCount("2026-09-05T14:31:00.000Z", input: nil),   // a refresh after the last real counter
        ]
        try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let r = try #require(CodexSessions.record(for: thread(f, id: "child")))
        #expect(r.usage.input == 49_191_436 - 45_420_620)
        #expect(r.usage.output == 1000)
        #expect(r.replayedTokens == 45_420_620)
        #expect(r.isChild)
    }

    /// Current Codex writes an MCP call as `name: "js", namespace: "mcp__<server>"`.
    @Test func namespacedMCPCallsAreAttributedToTheServer() throws {
        let dir = TestSandbox.tempDirectory("codex-ns")
        let f = dir.appending(path: "rollout-2026-09-05T10-00-00-ns.jsonl")
        let lines = [
            #"{"timestamp":"2026-09-05T14:00:00.000Z","type":"session_meta","payload":{"id":"ns","cwd":"/tmp/p","timestamp":"2026-09-05T14:00:00.000Z"}}"#,
            #"{"timestamp":"2026-09-05T14:00:01.000Z","type":"response_item","payload":{"type":"function_call","name":"js","namespace":"mcp__cua_repl","arguments":"{}","call_id":"c1"}}"#,
            #"{"timestamp":"2026-09-05T14:00:02.000Z","type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"ok"}}"#,
            #"{"timestamp":"2026-09-05T14:00:03.000Z","type":"response_item","payload":{"type":"function_call","name":"sleep","namespace":"clock","arguments":"{}","call_id":"c2"}}"#,
            #"{"timestamp":"2026-09-05T14:00:04.000Z","type":"response_item","payload":{"type":"function_call","name":"mcp__figma__get_screenshot","arguments":"{}","call_id":"c3"}}"#,
        ]
        try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let r = try #require(CodexSessions.record(for: thread(f, id: "ns")))
        #expect(r.toolCalls["mcp__cua_repl__js"] == 1)
        #expect(r.toolCalls["js"] == nil)
        #expect(r.toolCalls["sleep"] == 1)
        #expect(r.toolCalls["mcp__figma__get_screenshot"] == 1)
        #expect(r.toolResultChars["mcp__cua_repl__js"] == 2)
    }

    /// The newest block per limit family in each rollout, not the newest line: a thread on a second model
    /// family writes only that family's blocks for hours, and the main family's weekly went stale by 23 points.
    @Test func quotaTakesTheNewestBlockPerFamilyInEachRollout() throws {
        let dir = TestSandbox.tempDirectory("codex-quota")
        let f = dir.appending(path: "rollout-2026-09-05T10-00-00-q.jsonl")
        func block(_ ts: String, family: String, weekly: Double) -> String {
            "{\"timestamp\":\"\(ts)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":null,\"rate_limits\":{\"limit_id\":\"\(family)\",\"limit_name\":\"\(family)\",\"primary\":{\"used_percent\":1.0,\"window_minutes\":300,\"resets_at\":1800000000},\"secondary\":{\"used_percent\":\(weekly),\"window_minutes\":10080,\"resets_at\":1800600000}}}}"
        }
        let lines = [
            #"{"timestamp":"2026-09-05T14:00:00.000Z","type":"session_meta","payload":{"id":"q","cwd":"/tmp/p","timestamp":"2026-09-05T14:00:00.000Z"}}"#,
            block("2026-09-05T14:00:01.000Z", family: "codex", weekly: 24),
            block("2026-09-05T15:00:00.000Z", family: "codex", weekly: 47),
            block("2026-09-05T16:00:00.000Z", family: "codex_bengalfox", weekly: 0),
            block("2026-09-05T17:00:00.000Z", family: "codex_bengalfox", weekly: 0),
        ]
        try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        var idx = SessionIndex()
        idx.sessions = [SessionRecord(agent: .codex, sessionId: "q", projectPath: "/tmp/p", title: "q", firstPrompt: "", startedAt: Date(), endedAt: Date(),
                                      models: [], usage: TokenUsage(), costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                                      skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                                      contextWindow: nil, transcriptPath: f.path, transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: false,
                                      source: nil, resumeCommand: nil)]
        let (windows, _) = QuotaReader.readCodex(sessions: idx)
        let codexWeekly = windows.first { $0.key == "codex|10080" }
        #expect(codexWeekly?.usedPercent == 47)
        #expect(windows.first { $0.key == "codex_bengalfox|10080" }?.usedPercent == 0)
    }
}

// MARK: - Usage and projects

@Suite(.sandboxedWrites)
struct UsageSweepTests {
    private func session(_ id: String, agent: AgentKind, project: String, tools: [String: Int]) -> SessionRecord {
        SessionRecord(agent: agent, sessionId: id, projectPath: project, title: id, firstPrompt: "", startedAt: Date(), endedAt: Date(),
                      models: [], usage: TokenUsage(input: 10), costEstimate: nil, turns: 1, userMessages: 1, toolCalls: tools, toolResultChars: [:],
                      skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: 30_000, lastContextTokens: nil, contextWindow: nil,
                      transcriptPath: "/t/\(id)", transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
    }

    private func server(_ name: String, agent: AgentKind) -> MCPServerRecord {
        MCPServerRecord(agent: agent, scope: .user, projectPath: nil, pluginId: nil, name: name, transport: .stdio, command: "x", args: [], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [], enabled: true, enabledReason: nil, sourceFile: "/x", startupTimeoutSec: nil, toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: nil, commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    /// A `github` server configured for two agents used to show the sum of both agents' calls on each row.
    @Test func mcpUsageIsNotMergedAcrossAgents() {
        var idx = SessionIndex()
        idx.sessions = [session("c", agent: .claude, project: "/p", tools: ["mcp__github__search": 7]),
                        session("x", agent: .codex, project: "/p", tools: ["mcp__github__search": 2])]
        var inv = Inventory()
        inv.mcpServers = [server("github", agent: .claude), server("github", agent: .codex)]
        let applied = UsageAggregator.apply(usage: UsageAggregator.aggregate(sessions: idx, inventory: inv), to: inv)
        #expect(applied.mcpServers.first { $0.agent == .claude }?.usageCount == 7)
        #expect(applied.mcpServers.first { $0.agent == .codex }?.usageCount == 2)
    }

    /// Session records keep the agent's own spelling (`/private/tmp/x`); the project list is keyed by the
    /// normalised path. Everything that joins the two has to normalise the same way.
    @Test func projectPathsAreComparedNormalised() {
        #expect(ProjectAssembler.normalize("/private/tmp/x/") == ProjectAssembler.normalize("/tmp/x"))
        #expect(ProjectAssembler.normalize("~/a/../b") == FS.home.appending(path: "b").path)
    }

    /// The per-file stray findings and the batch that gathers them name the same bytes.
    @Test func reclaimableBytesCountEachPathOnce() {
        func finding(_ id: String, paths: [String], bytes: Int64) -> DoctorFinding {
            DoctorFinding(id: id, severity: .low, category: .hygiene, agent: nil, title: id, detail: "", evidence: [], paths: paths, fixes: [], reclaimBytes: bytes)
        }
        let findings = [finding("a", paths: ["/a"], bytes: 100), finding("b", paths: ["/b"], bytes: 200), finding("c", paths: ["/c"], bytes: 300),
                        finding("batch", paths: ["/a", "/b", "/c"], bytes: 600), finding("other", paths: ["/d"], bytes: 50)]
        #expect(DoctorFinding.reclaimableBytes(of: findings) == 650)
    }
}
