import Testing
import Foundation
@testable import Herdway

/// Regressions for the fourth bug sweep (2026-09-08). Each test states the input shape that was mishandled —
/// a line ending a vendor writes, a settings file Claude Code merges, a field nothing ever filled in — rather
/// than a synthetic minimum.

// MARK: - A newline Swift does not split on
//
// Swift compares a `Character`, and CRLF is one grapheme cluster, so `split(separator: "\n")` returns a CRLF
// document as a single line. The sweep before this one fixed the parsers; these are the two readers it left.

@Suite(.sandboxedWrites)
struct EventStreamSweepTests {
    private func frame(_ separator: String) -> String {
        "event: message\(separator)data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[]}}\(separator)\(separator)"
    }

    /// `sse-starlette` — what the official Python MCP SDK serves `text/event-stream` with — separates fields
    /// with CRLF. Splitting that body on "\n" yielded one line beginning `event:`, no `data:` line at all and
    /// therefore no message: the bench reported "empty response" for a server that had answered correctly.
    @Test func eventStreamMessagesSurviveEveryLineEndingTheSpecAllows() {
        for separator in ["\n", "\r\n", "\r"] {
            let messages = MCPHTTPClient.messages(inEventStream: frame(separator))
            #expect(messages.count == 1, "separator \(separator.debugDescription) yielded \(messages.count) messages")
            #expect((messages.first?["id"] as? Int) == 1)
        }
    }

    /// Comments, retry lines and the blank line between events carry no payload and must not be parsed.
    @Test func eventStreamIgnoresEverythingThatIsNotData() {
        let body = ": keep-alive\r\nretry: 3000\r\nevent: message\r\ndata: {\"id\":7}\r\n\r\n"
        let messages = MCPHTTPClient.messages(inEventStream: body)
        #expect(messages.count == 1)
        #expect((messages.first?["id"] as? Int) == 7)
    }

    /// A hook script written on Windows opens `#!/usr/bin/env python3\r\n`. Read as one line, the shebang is
    /// the whole 200-byte head of the file, which names no interpreter Herdway has a start-up cost for.
    @Test func shebangIsReadFromACRLFScript() throws {
        let dir = TestSandbox.tempDirectory("shebang")
        for (name, separator) in [("unix.sh", "\n"), ("dos.sh", "\r\n")] {
            let url = dir.appending(path: name)
            try Data("#!/usr/bin/env python3\(separator)print(1)\(separator)".utf8).write(to: url)
            #expect(HookScanner.shebangInterpreter(url.path) == "python3", "\(name) read the wrong interpreter")
        }
    }

    /// `#!/usr/bin/env <interpreter>` is the shebang almost every hook script uses, and it resolved to `env`:
    /// the search for the token after `env` compared each one with the bare string "env" while the token in
    /// hand is the path `/usr/bin/env`, so the first token always matched. The interpreter decides the
    /// per-call start-up cost Herdway charges the hook — 45 ms for python3, 8 for bun — and names it in the
    /// Doctor's "runs on every tool call" finding; "env" is in neither table.
    @Test func shebangResolvesTheInterpreterEnvRuns() throws {
        let dir = TestSandbox.tempDirectory("shebang-env")
        let cases: [(String, String, String?)] = [
            ("plain.py", "#!/usr/bin/env python3\n", "python3"),
            ("split.js", "#!/usr/bin/env -S node --enable-source-maps\n", "node"),
            ("assigned.rb", "#!/usr/bin/env RUBYOPT=-w ruby\n", "ruby"),
            ("direct.sh", "#!/bin/bash -e\n", "bash"),
            ("bare.sh", "#!/usr/bin/env\n", "env"),
            ("none.txt", "print(1)\n", nil),
        ]
        for (name, body, expected) in cases {
            let url = dir.appending(path: name)
            try Data(body.utf8).write(to: url)
            #expect(HookScanner.shebangInterpreter(url.path) == expected, "\(name) read \(HookScanner.shebangInterpreter(url.path) ?? "nil")")
        }
        // The cost the interpreter decides, which is the reason the name matters.
        #expect(HookScanner.interpreterStartupMs["python3"] == 45)
        #expect(HookScanner.interpreterStartupMs["env"] == nil)
    }
}

// MARK: - What a fix did, when it did not write a file

@Suite(.sandboxedWrites)
struct FixKindRecordedTests {
    /// `FixRecord.fixKind` exists so an undo can explain itself in the fix's own terms — "a process Herdway
    /// stopped cannot be restarted", "nothing was moved: the files were already gone". The one site that
    /// builds these rows left it at its `.reveal` default, so every such card said "this fix changed no file".
    @Test func aRecordOfAnAppliedFixCarriesWhatTheFixWas() {
        let pid: Int32 = 999_999
        let fix = FixAction(label: "Quit pid \(pid)", kind: .terminateProcess(pid: pid, command: "node server.js"), destructive: true)
        let record = FixRecord.applied(fix, label: fix.label, finding: nil, writes: [],
                                       metrics: [FixMetric(kind: .orphanProcesses, label: "Still running", pids: [pid])],
                                       before: [nil])
        if case .terminateProcess(let recordedPid, _) = record.fixKind {
            #expect(recordedPid == pid)
        } else {
            Issue.record("fixKind was \(record.fixKind), not the terminateProcess that ran")
        }
        // The sentence the Backups card shows, which is what the field is for.
        #expect(UndoExecutor.state(for: record).reason?.contains("cannot be restarted") == true)
    }

    /// The finding a fix came from still travels with the row, and an undo of it keeps the original's kind so
    /// the second card can explain itself too.
    @Test func anUndoKeepsTheKindOfTheFixItReverses() throws {
        let dir = TestSandbox.tempDirectory("undo-kind")
        let file = dir.appending(path: "settings.json")
        try Data("{\"a\":1}\n".utf8).write(to: file)
        let fix = FixAction(label: "Set a", kind: .claudeSetting(file: file.path, key: "a", jsonValue: "2"))
        let recorder = WriteRecorder()
        try WriteJournal.$recorder.withValue(recorder) {
            try ClaudeSettingsEditor.set(file: file.path, key: "a", jsonValue: "2")
        }
        let record = FixRecord.applied(fix, label: fix.label, finding: nil, writes: recorder.recorded, metrics: [], before: [])
        let undo = try UndoExecutor.undo(record)
        #expect(undo.fixKind == record.fixKind)
        #expect(JSONC.object(at: file)?.int("a") == 1, "the backup was restored")
    }

    /// A `trashMany` whose files have already gone writes nothing, and the reason it cannot be undone is that
    /// there was nothing to move — not that the fix changed no file, which reads as a fix that did nothing.
    @Test func aTrashThatMovedNothingSaysSo() {
        var record = FixRecord(id: "r1", appliedAt: Date(), origin: .fix, fixID: "f1", fixLabel: "Move all to Trash",
                               fixKind: .trashMany(paths: ["/tmp/gone"]), findingID: nil, findingTitle: nil, agent: nil,
                               writes: [], metrics: [], before: [], after: [])
        #expect(UndoExecutor.state(for: record).reason?.contains("already gone") == true)
        record.fixKind = .reveal(path: "")
        #expect(UndoExecutor.state(for: record).reason?.contains("already gone") == false)
    }
}

// MARK: - The reclaimable total, and the order the Doctor hands its findings over in

@Suite(.sandboxedWrites)
struct ReclaimableTotalTests {
    private func finding(_ id: String, severity: FindingSeverity, paths: [String], bytes: Int64) -> DoctorFinding {
        DoctorFinding(id: id, severity: severity, category: .hygiene, agent: nil, title: id, detail: "",
                      evidence: [], paths: paths, fixes: [], reclaimBytes: bytes)
    }

    /// Every path is counted exactly once, whatever order the findings arrive in.
    ///
    /// The Doctor sorts by severity before anything reads the total, and a stray whose reason begins
    /// "Abandoned" is `.low` while one that begins "Backup" is `.info` — so the `.low` batch that gathers both
    /// arrived *before* the `.info` per-file findings. The batch was counted, marked their paths seen, and
    /// those findings were then skipped as duplicates: their bytes were in neither number.
    @Test func eachPathIsCountedOnceInEveryOrder() {
        let perFileA = finding("stray./a", severity: .low, paths: ["/a"], bytes: 100)
        let perFileB = finding("stray./b", severity: .info, paths: ["/b"], bytes: 200)
        let batch = finding("stray.batch", severity: .low, paths: ["/a", "/b"], bytes: 300)
        // The order the Doctor's own severity sort produces: the batch between the two per-file findings.
        #expect(DoctorFinding.reclaimableBytes(of: [perFileA, batch, perFileB]) == 300)
        // And every other order agrees with it.
        #expect(DoctorFinding.reclaimableBytes(of: [perFileA, perFileB, batch]) == 300)
        #expect(DoctorFinding.reclaimableBytes(of: [batch, perFileA, perFileB]) == 300)
    }

    /// A batch whose files have no per-file finding of their own is still counted; nothing else names them.
    @Test func aBatchNobodyElseNamesIsCounted() {
        let batch = finding("stray.batch", severity: .low, paths: ["/a", "/b"], bytes: 300)
        let unrelated = finding("disk.reclaim./c", severity: .low, paths: ["/c"], bytes: 50)
        #expect(DoctorFinding.reclaimableBytes(of: [batch, unrelated]) == 350)
    }
}

// MARK: - A row that must not describe a different project on each launch

@Suite(.sandboxedWrites)
struct SwitchDeterminismTests {
    private func forecast(_ project: String, listing: Int) -> ContextForecast {
        ContextForecast(agent: .claude, projectPath: project, items: [], contextWindow: 200_000,
                        measuredFirstTurn: [], culledSkills: [], truncatedSkillDescriptions: [],
                        skillListingChars: listing, skillListingBudgetChars: 8_000)
    }

    /// `forecasts.values.first { … }` walks a dictionary, and Swift seeds its hashing per process, so the
    /// Skill-listing-budget row described whichever project the hash happened to put first — a different one
    /// on each launch with no change in the data, and the listing size differs between projects because a
    /// project can carry skills and commands of its own.
    ///
    /// Asserted as the rule rather than by running it twice: a dictionary's order is fixed *within* one
    /// process, so a repeat inside a test would agree with itself while still differing between launches.
    /// Naming the project the rule picks is the only assertion that fails when the rule goes away.
    @Test func theSkillBudgetRowNamesTheProjectTheRuleChooses() {
        var forecasts: [String: ContextForecast] = [:]
        for (p, listing) in [("/z/last", 7_000), ("/a/first", 3_000), ("/m/middle", 5_000)] {
            forecasts[ContextForecast.key(agent: .claude, projectPath: p)] = forecast(p, listing: listing)
        }
        #expect(SwitchInventory.representativeForecast(forecasts, agent: .claude)?.projectPath == "/a/first")
        #expect(SwitchInventory.representativeForecast(forecasts, agent: .codex) == nil)
        // A forecast with no budget of its own says nothing about the budget and is not eligible.
        forecasts[ContextForecast.key(agent: .claude, projectPath: "/0/unbudgeted")] =
            ContextForecast(agent: .claude, projectPath: "/0/unbudgeted", items: [], contextWindow: 200_000,
                            measuredFirstTurn: [], culledSkills: [], truncatedSkillDescriptions: [],
                            skillListingChars: 1_000, skillListingBudgetChars: 0)
        #expect(SwitchInventory.representativeForecast(forecasts, agent: .claude)?.projectPath == "/a/first")
    }

    /// Given the project list, the row describes the project the Skills header already describes — the most
    /// recently used one that still exists — so the two surfaces cannot print different sizes for one listing.
    @Test func theRowFollowsTheProjectTheSkillsHeaderShows() {
        var forecasts: [String: ContextForecast] = [:]
        for (p, listing) in [("/z/last", 7_000), ("/a/first", 3_000)] {
            forecasts[ContextForecast.key(agent: .claude, projectPath: p)] = forecast(p, listing: listing)
        }
        func project(_ path: String, exists: Bool) -> ProjectRecord {
            ProjectRecord(path: path, name: URL(fileURLWithPath: path).lastPathComponent, exists: exists, isGitRepo: false,
                          agents: [:], localSkillCount: 0, localAgentCount: 0, localCommandCount: 0, localHookCount: 0,
                          localMCPCount: 0, instructionFileCount: 0, hasProjectMCPJson: false, lastUsed: nil)
        }
        // `inventory.projects` is most-recently-used first; the first that still exists is the lead.
        let projects = [project("/gone", exists: false), project("/z/last", exists: true), project("/a/first", exists: true)]
        #expect(SwitchInventory.representativeForecast(forecasts, agent: .claude, projects: projects)?.projectPath == "/z/last")
        // A lead with no forecast of its own falls back to the fixed rule rather than to nothing.
        #expect(SwitchInventory.representativeForecast(forecasts, agent: .claude, projects: [project("/elsewhere", exists: true)])?.projectPath == "/a/first")
    }

    /// The same defect, one level up and left behind when the row above it was fixed: `mostRecentForecast`
    /// is the property `representativeForecast` says it follows, and its own fallback still read
    /// `forecasts.values.first { … }`.
    ///
    /// It matters because three surfaces print that forecast's `contextWindow` under a Claude label — the
    /// Overview's "Startup context · Claude" tile, the verdict strip and the Skills header — and a lead
    /// project Claude has no forecast for is ordinary on a machine running several agents. Whichever agent
    /// the hash put first supplied the window, and its length differs by agent.
    ///
    /// Asserted as the rule, over several project paths: the keys differ per path, so one path could agree
    /// with the old behaviour by luck where twelve cannot.
    @Test func theForecastEveryClaudeLabelledWindowReadsIsChosenByAStableRule() throws {
        func other(_ agent: AgentKind, _ project: String, window: Int) -> ContextForecast {
            ContextForecast(agent: agent, projectPath: project, items: [], contextWindow: window,
                            measuredFirstTurn: [], culledSkills: [], truncatedSkillDescriptions: [],
                            skillListingChars: 0, skillListingBudgetChars: 0)
        }
        func project(_ path: String) -> ProjectRecord {
            ProjectRecord(path: path, name: URL(fileURLWithPath: path).lastPathComponent, exists: true, isGitRepo: false,
                          agents: [:], localSkillCount: 0, localAgentCount: 0, localCommandCount: 0, localHookCount: 0,
                          localMCPCount: 0, instructionFileCount: 0, hasProjectMCPJson: false, lastUsed: nil)
        }
        // Every agent but Claude, so the lead project has no Claude forecast and the fallback decides.
        let others = AgentKind.allCases.filter { $0 != .claude }
        let lowest = try #require(others.min { $0.rawValue < $1.rawValue })
        for n in 1...12 {
            let lead = "/herdway-fixture/project-\(n)"
            var forecasts: [String: ContextForecast] = [:]
            for (i, agent) in others.enumerated() {
                forecasts[ContextForecast.key(agent: agent, projectPath: lead)] = other(agent, lead, window: 100_000 + i)
            }
            // A Claude forecast for a different project must not be taken for this one's.
            forecasts[ContextForecast.key(agent: .claude, projectPath: "/herdway-fixture/elsewhere")] =
                other(.claude, "/herdway-fixture/elsewhere", window: 999)
            let picked = AppModel.mostRecentForecast(forecasts, projects: [project(lead)])
            #expect(picked?.agent == lowest,
                    "the window under a Claude label came from \(picked?.agent.rawValue ?? "nothing") for \(lead)")
        }
    }

    /// Claude's own forecast still wins when there is one, and a lead with no forecast at all has none.
    @Test func claudesOwnForecastIsPreferredForTheLeadProject() {
        func project(_ path: String, exists: Bool = true) -> ProjectRecord {
            ProjectRecord(path: path, name: URL(fileURLWithPath: path).lastPathComponent, exists: exists, isGitRepo: false,
                          agents: [:], localSkillCount: 0, localAgentCount: 0, localCommandCount: 0, localHookCount: 0,
                          localMCPCount: 0, instructionFileCount: 0, hasProjectMCPJson: false, lastUsed: nil)
        }
        let lead = "/herdway-fixture/lead"
        var forecasts: [String: ContextForecast] = [:]
        for agent in [AgentKind.claude, .codex] {
            forecasts[ContextForecast.key(agent: agent, projectPath: lead)] =
                ContextForecast(agent: agent, projectPath: lead, items: [], contextWindow: agent == .claude ? 200_000 : 272_000,
                                measuredFirstTurn: [], culledSkills: [], truncatedSkillDescriptions: [],
                                skillListingChars: 0, skillListingBudgetChars: 0)
        }
        #expect(AppModel.mostRecentForecast(forecasts, projects: [project(lead)])?.agent == .claude)
        #expect(AppModel.mostRecentForecast(forecasts, projects: [project("/herdway-fixture/other")]) == nil)
        // A project that no longer exists is not the lead, and a temporary one is never it.
        #expect(AppModel.mostRecentForecast(forecasts, projects: [project("/gone", exists: false), project(lead)])?.projectPath == lead)
        #expect(AppModel.mostRecentForecast(forecasts, projects: [project("/tmp/scratch"), project(lead)])?.projectPath == lead)
    }

    /// And the row the user reads is built from it, so the two cannot drift apart.
    @Test func theSkillBudgetRowIsBuiltFromThatForecast() {
        var forecasts: [String: ContextForecast] = [:]
        for (p, listing) in [("/z/last", 7_000), ("/a/first", 3_000)] {
            forecasts[ContextForecast.key(agent: .claude, projectPath: p)] = forecast(p, listing: listing)
        }
        let claude = ClaudeConfig(home: FS.home.appending(path: ".claude"), userSettingsPath: "/x/settings.json", userSettings: [:])
        let codex = CodexConfig(home: FS.home.appending(path: ".codex"), configPath: "/x/config.toml", text: "")
        let inventory = Inventory(agents: [AgentStatus(kind: .claude, homeExists: true, cliPath: "/usr/bin/claude",
                                                       version: "2.1.0", homePath: "/x", dataSizeBytes: 0, lastActivity: nil)])
        let rows = SwitchInventory.build(inventory: inventory, sessions: SessionIndex(), bench: [:], forecasts: forecasts,
                                         claude: claude, codex: codex, environment: [:])
        let row = rows.first { $0.key == "skillListingBudgetFraction" }
        #expect(row?.effective?.hasPrefix("3,000 chars") == true, "row read: \(row?.effective ?? "nil")")
    }
}

// MARK: - The settings file Claude Code merges over the shared one

@Suite(.sandboxedWrites)
struct UserLocalSettingsTests {
    private func config(user: [String: Any], local: [String: Any]) -> ClaudeConfig {
        ClaudeConfig(home: FS.home.appending(path: ".claude"), userSettingsPath: "/x/settings.json",
                     userSettings: user, state: [:], localSettings: local)
    }

    /// `settings.local.json` is merged over `settings.json` at user scope — the app's own `userSetting(_:)`
    /// resolves every other key that way, and `ClaudeConfig.retention` checks the local file first. These two
    /// maps read only the shared file, so a skill disabled locally still counted as enabled: it stayed in the
    /// listing budget, in the context forecast and out of the "disabled" state the Skills table shows.
    @Test func skillOverridesMergeTheLocalFileOverTheSharedOne() {
        let c = config(user: ["skillOverrides": ["shared": "off", "both": "name-only"]],
                       local: ["skillOverrides": ["local": "off", "both": "off"]])
        let merged = c.skillOverrides()
        #expect(merged["shared"] == "off")
        #expect(merged["local"] == "off")
        #expect(merged["both"] == "off", "the nearer file wins for a key both set")
    }

    @Test func enabledPluginsMergeTheLocalFileOverTheSharedOne() {
        let c = config(user: ["enabledPlugins": ["a@m": true, "b@m": true]],
                       local: ["enabledPlugins": ["b@m": false, "c@m": true]])
        let merged = c.enabledPlugins()
        #expect(merged["a@m"] == true)
        #expect(merged["b@m"] == false)
        #expect(merged["c@m"] == true)
    }

    /// Both files declare hooks and Claude Code runs both sets, exactly as it does at project scope — which
    /// is where Herdway already reads the pair. At user scope it read `settings.json` alone, so a hook declared
    /// in `settings.local.json` was in no inventory, no finding and no start-up cost.
    @Test func userScopeSettingsFilesAreBothOffered() {
        let c = config(user: ["hooks": ["PreToolUse": []]], local: ["hooks": ["SessionStart": []]])
        let files = c.userSettingsFiles
        #expect(files.count == 2)
        #expect(files.first?.path == c.localSettingsPath, "nearest scope first, as projectSettingsFiles orders them")
        #expect(files.last?.path == c.userSettingsPath)
        // A file that sets nothing is not offered, so a caller never parses an empty dictionary.
        #expect(config(user: ["hooks": [:]], local: [:]).userSettingsFiles.count == 1)
    }
    // `disabledMcpServersUnionBothUserFiles` pinned a union of `disabledMcpServers` across the user settings
    // files. Claude Code reads that key from the project's entry in `~/.claude.json` and nowhere else, so the
    // accessor is gone; `SweepTenClaudeMCPSwitchTests` states where the key really lives.
}

// MARK: - Two servers of one agent that share a name

@Suite(.sandboxedWrites)
struct SwitchRowIdentityTests {
    private func server(name: String, scope: ConfigScope, projectPath: String?, sourceFile: String) -> MCPServerRecord {
        MCPServerRecord(agent: .claude, scope: scope, projectPath: projectPath, pluginId: nil, name: name,
                        transport: .stdio, command: "/bin/echo", args: [], envKeys: [], unresolvedEnvVars: [],
                        url: nil, headerKeys: [], enabled: true, enabledReason: nil, sourceFile: sourceFile,
                        startupTimeoutSec: nil, toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [],
                        resolvedCommand: "/bin/echo", commandFound: true, usageCount: 0, outputCharsTotal: 0,
                        lastUsed: nil, issues: [])
    }

    private func bench(_ id: String) -> MCPBenchResult {
        MCPBenchResult(serverId: id, date: Date(), ok: true, error: nil, initializeMs: 120, toolsListMs: 5, totalMs: 130,
                       toolCount: 1, resourceCount: 0, promptCount: 0, schemaBytes: 10, schemaTokensEstimate: 4,
                       serverName: nil, serverVersion: nil, protocolVersion: nil, tools: [], stderrTail: "", resolvedCommand: nil)
    }

    /// A `github` server in `~/.claude.json` and a `github` in a project's `.mcp.json` are two servers of one
    /// agent with one name, and neither names a file when nothing configures its start-up timeout — so both
    /// rows had the id `claude|MCP_TIMEOUT · github|-`. A duplicate id silently drops a row from a SwiftUI
    /// `ForEach`, which is why `QuotaWindow.id` carries a discriminator too.
    @Test func twoServersOfOneNameGetTwoRows() {
        let user = server(name: "github", scope: .user, projectPath: nil, sourceFile: "/Users/x/.claude.json")
        let project = server(name: "github", scope: .project, projectPath: "/Users/x/repo", sourceFile: "/Users/x/repo/.mcp.json")
        var inventory = Inventory(agents: [AgentStatus(kind: .claude, homeExists: true, cliPath: "/usr/bin/claude",
                                                       version: "2.1.0", homePath: "/x", dataSizeBytes: 0, lastActivity: nil)])
        inventory.mcpServers = [user, project]
        let claude = ClaudeConfig(home: FS.home.appending(path: ".claude"), userSettingsPath: "/x/settings.json", userSettings: [:])
        let codex = CodexConfig(home: FS.home.appending(path: ".codex"), configPath: "/x/config.toml", text: "")
        let rows = SwitchInventory.build(inventory: inventory, sessions: SessionIndex(),
                                         bench: [user.id: bench(user.id), project.id: bench(project.id)],
                                         forecasts: [:], claude: claude, codex: codex, environment: [:])
        let timeoutRows = rows.filter { $0.key.hasSuffix("· github") }
        #expect(timeoutRows.count == 2)
        #expect(Set(timeoutRows.map(\.id)).count == 2, "two rows shared one id: \(timeoutRows.map(\.id))")
        // And they can be told apart on screen, not only in the model.
        #expect(Set(timeoutRows.map(\.title)).count == 2, "two rows shared one title: \(timeoutRows.map(\.title))")
    }
}
