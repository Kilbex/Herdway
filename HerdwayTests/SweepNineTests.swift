import Testing
import Foundation
@testable import Herdway

/// Regressions for the defects found in the 2026-09-14 bug sweep. Each one was confirmed to fail without its
/// fix; each states the shape of the real file or command that produces it rather than a synthetic minimum.

// MARK: - A `[table]` header declares its table even when nothing follows it

/// `TOMLParser.parseHeader` created the table and threw it away (`_ = try tableAt(keys, create: true)`), so a
/// header with no key/value pairs of its own left no table in the document. TOML 1.0 says the header itself
/// defines the table, and the shape is ordinary in a real `config.toml`: a server whose `command` is commented
/// out while it is being debugged, a `[projects."…"]` entry with no `trust_level`.
///
/// It is not a cosmetic gap. `CodexConfig.mcpServers`, `.plugins`, `.marketplaces`, `.allProjects`,
/// `.trustedProjects` and `.customAgents` all read the parsed tree, so such a server had no row in Inventory
/// and no Doctor finding about its missing command, and such a project never reached
/// `ProjectDiscovery.knownProjects` — meaning its own skills, sub-agents, hooks, MCP servers and instruction
/// files were never scanned.
@Suite(.sandboxedWrites)
struct SweepNineEmptyTomlTableTests {
    private func codex(_ text: String) -> CodexConfig {
        CodexConfig(home: URL(fileURLWithPath: "/tmp/herdway-fixture/.codex"),
                    configPath: "/tmp/herdway-fixture/.codex/config.toml", text: text)
    }

    @Test func aHeaderWithNoKeysStillDeclaresItsTable() {
        let doc = TOMLParser.parse("[a.b]")
        #expect(doc.error == nil)
        #expect(doc.value(at: ["a", "b"])?.table != nil)
    }

    @Test func everyHeaderInADocumentResolvesToATable() {
        let text = """
        model = "gpt"

        [mcp_servers.foo]
        # command = "npx -y @acme/server"

        [mcp_servers.bar]
        command = "x"

        [projects."/tmp/x"]
        trust_level = "trusted"

        [projects."/tmp/y"]
        """
        let doc = TOMLParser.parse(text)
        #expect(doc.error == nil)
        for header in doc.headers where !header.isArray {
            #expect(doc.value(at: header.path)?.table != nil,
                    "[\(header.path.joined(separator: "."))] is declared in the file and missing from the document")
        }
    }

    /// The two readers a missing table actually costs something: an MCP server with no row, and a project
    /// that is never walked.
    @Test func aCommentedOutServerIsStillAConfiguredServer() {
        let c = codex("""
        [mcp_servers.foo]
        # command = "npx -y @acme/server"

        [mcp_servers.bar]
        command = "x"
        """)
        #expect(c.mcpServers.keys.sorted() == ["bar", "foo"])
    }

    @Test func aProjectEntryWithNoKeysIsStillAKnownProject() {
        let c = codex("""
        [projects."/tmp/x"]
        trust_level = "trusted"

        [projects."/tmp/y"]
        """)
        #expect(c.allProjects.sorted() == ["/tmp/x", "/tmp/y"])
        #expect(c.trustedProjects == ["/tmp/x"])
    }

    // The rest of the parser is unchanged by the fix, and these are the cases a careless version of it breaks.

    @Test func keysStillLandInTheirTable() {
        let doc = TOMLParser.parse("""
        [a]
        x = 1

        [a.b]
        y = 2
        """)
        #expect(doc.error == nil)
        #expect(doc.value(at: ["a", "x"])?.int == 1)
        #expect(doc.value(at: ["a", "b", "y"])?.int == 2)
    }

    @Test func aSuperTableWrittenAfterItsChildStillMerges() {
        let doc = TOMLParser.parse("""
        [a.b]
        x = 1

        [a]
        y = 2
        """)
        #expect(doc.error == nil)
        #expect(doc.value(at: ["a", "b", "x"])?.int == 1)
        #expect(doc.value(at: ["a", "y"])?.int == 2)
    }

    @Test func aRedefinedTableIsStillRefused() {
        let doc = TOMLParser.parse("""
        [a]
        x = 1

        [a]
        y = 2
        """)
        #expect(doc.redefinedTables == ["a"])
    }

    @Test func anArrayOfTablesIsNotTurnedIntoATable() {
        let doc = TOMLParser.parse("""
        [[skills.config]]
        path = "/a"
        enabled = false

        [[skills.config]]
        path = "/b"
        """)
        #expect(doc.error == nil)
        #expect(doc.value(at: ["skills", "config"])?.array?.count == 2)
        #expect(doc.value(at: ["skills", "config"])?.array?.first?["path"]?.string == "/a")
    }

    /// The editor writes into a file the parser read, so the fix must not move where an edit lands.
    @Test func theEditorStillWritesIntoAHeaderThatHadNoKeys() throws {
        let text = "[mcp_servers.foo]\n\n[mcp_servers.bar]\ncommand = \"y\"\n"
        let out = try CodexConfigEditor.set(key: "enabled", literal: "false", inTable: "mcp_servers.foo", text: text)
        let doc = TOMLParser.parse(out)
        #expect(doc.error == nil)
        #expect(doc.value(at: ["mcp_servers", "foo", "enabled"])?.bool == false)
        #expect(doc.value(at: ["mcp_servers", "bar", "command"])?.string == "y")
    }
}

// MARK: - `/usr/bin/env python3 hook.py` names python3, not env

/// `HookScanner.analyze` read the first token of a hook command as either an interpreter or the script
/// itself. `env` is neither: it is the launcher almost every portable hook is written with. The path form
/// (`/usr/bin/env python3 …`) therefore resolved `/usr/bin/env` as the hook's **script**, and the bare form
/// (`env python3 …`) reported the interpreter as `"env"`.
///
/// `shebangInterpreter` was given exactly this rule once already, for `#!/usr/bin/env python3`, and its own
/// comment records what the wrong answer looked like: "env hook on every tool call". Three things go wrong
/// when the command line has the same shape:
///
/// * start-up cost. `interpreterStartupMs` has no `env` row, so a Python hook was charged 7 ms where it costs
///   50 — under the Doctor's 40 ms threshold, so `hook.slow` could never fire for one.
/// * `scriptPath`. It pointed at `/usr/bin/env`, which exists and is executable, so "Hook script missing" and
///   "not executable" could not fire either — for a hook whose real script may be absent.
/// * the security scan, which read the system `env` binary instead of the hook.
@Suite(.sandboxedWrites)
struct SweepNineEnvLauncherHookTests {
    private func analyze(_ command: String, project: String? = nil) -> (interpreter: String?, script: String?, direct: Bool) {
        HookScanner.analyze(command: command, projectPath: project, pluginId: nil, file: "/tmp/settings.json")
    }

    @Test func thePathFormNamesTheInterpreterAndTheScript() {
        let r = analyze("/usr/bin/env python3 /x/y.py")
        #expect(r.interpreter == "python3")
        #expect(r.script == "/x/y.py")
        #expect(r.direct == false)
    }

    @Test func theBareFormNamesTheInterpreterToo() {
        #expect(analyze("env python3 /x/y.py").interpreter == "python3")
    }

    @Test func envFlagsAndAssignmentsAreNotTheInterpreter() {
        #expect(analyze("/usr/bin/env -S node /x/y.js").interpreter == "node")
        #expect(analyze("/usr/bin/env -S node /x/y.js").script == "/x/y.js")
        #expect(analyze("/usr/bin/env PYTHONPATH=/x python3 /x/y.py").interpreter == "python3")
        #expect(analyze("/usr/bin/env PYTHONPATH=/x python3 /x/y.py").script == "/x/y.py")
    }

    /// A script handed to `env` directly keeps the rule the direct form has: it is the command, so it needs
    /// the execute bit, and its own shebang names the interpreter.
    @Test func aScriptLaunchedThroughEnvIsStillRunDirectly() {
        let r = analyze("/usr/bin/env /abs/run.sh")
        #expect(r.script == "/abs/run.sh")
        #expect(r.direct == true)
    }

    /// Relative paths still resolve against the project, which is the working directory Claude Code gives a
    /// hook whichever settings file declared it.
    @Test func aRelativeScriptStillResolvesAgainstTheProject() {
        #expect(analyze("/usr/bin/env python3 .claude/hooks/a.py", project: "/proj").script == "/proj/.claude/hooks/a.py")
    }

    /// The numbers the record carries, which is where the defect was visible: a hook on every tool call is
    /// over the Doctor's 40 ms threshold, and the script it names is the hook rather than `/usr/bin/env`.
    @Test func theRecordCarriesTheInterpretersStartupCost() throws {
        let hooks: [String: Any] = ["PreToolUse": [["hooks": [["type": "command", "command": "/usr/bin/env python3 /x/y.py"]]]]]
        let source = HookScanner.Source(file: "/tmp/settings.json", agent: .claude, scope: .user, projectPath: nil, pluginId: nil)
        let record = try #require(HookScanner.parseClaudeStyle(hooks, source: source).first)
        #expect(record.interpreter == "python3")
        #expect(record.scriptPath == "/x/y.py")
        #expect(record.firesOnEveryTool)
        #expect(record.estimatedStartupMs >= 40, "≈\(record.estimatedStartupMs) ms — under the Doctor's threshold for a hook on every tool call")
    }

    /// Everything that was already right stays right.
    @Test func plainInterpreterAndDirectScriptFormsAreUnchanged() {
        let plain = analyze("python3 /x/y.py")
        #expect(plain.interpreter == "python3")
        #expect(plain.script == "/x/y.py")
        #expect(plain.direct == false)

        let direct = analyze("/abs/run.sh")
        #expect(direct.script == "/abs/run.sh")
        #expect(direct.direct == true)

        #expect(analyze("jq -r .x").interpreter == "jq")
        #expect(analyze("env").interpreter == nil)
    }
}

// MARK: - The heaviest-startup finding names the same project on every scan

/// `DoctorEngine` ranked the heavy-startup forecasts by measured median alone. `forecasts` is a dictionary,
/// Swift seeds its hashing per process, and `sorted(by:)` is not documented as stable — so two projects whose
/// median is equal swapped places between launches with no change in the data, and `worst` is what the
/// finding's title, its evidence list and its "Open …" buttons all name.
///
/// The same defect `stableID`, `representativeForecast` and this file's own final `out.sorted` were given a
/// tiebreak for.
@Suite(.sandboxedWrites)
struct SweepNineHeavyStartupOrderTests {
    private func forecast(_ path: String, median: Int) -> ContextForecast {
        ContextForecast(agent: .claude, projectPath: path,
                        items: [ContextItem(category: .systemPrompt, label: "system prompt", tokens: 20_000, bytes: 0,
                                            path: nil, note: "calibrated from your sessions", isEstimated: true, deferred: false),
                                ContextItem(category: .instructions, label: "CLAUDE.md", tokens: 12_000, bytes: 0,
                                            path: path + "/CLAUDE.md", note: nil, isEstimated: true, deferred: false)],
                        contextWindow: 200_000, measuredFirstTurn: [median], culledSkills: [],
                        truncatedSkillDescriptions: [], skillListingChars: 0, skillListingBudgetChars: 0)
    }

    private func heavyFinding(_ forecasts: [ContextForecast]) async throws -> DoctorFinding {
        let map = Dictionary(uniqueKeysWithValues: forecasts.map { ($0.key, $0) })
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: map,
                                                     bench: [:], disk: DiskReport(), environment: [:])
        return try #require(findings.first { $0.id == "context.heavy.claude" })
    }

    /// Eight projects on one median. With a tiebreak the ranked order is the path order, whichever order the
    /// forecasts arrive in; without one it is `Dictionary.values`, which Swift seeds per process — so the
    /// evidence list, the title's project and the "Open …" buttons were whichever project the hash put first.
    @Test func tiedProjectsAreRankedByPathSoTheCardCannotSwap() async throws {
        let paths = (0..<8).map { "/p/project-\($0)" }
        let tied = paths.map { forecast($0, median: 60_000) }
        let first = try await heavyFinding(tied)
        let second = try await heavyFinding(tied.reversed())
        #expect(first.evidence == second.evidence)
        #expect(first.title == second.title)
        #expect(first.paths == second.paths)

        // evidence[0] summarises `worst`; the rest are the ranked list, seven of the eight.
        let ranked = first.evidence.dropFirst().map { String($0.prefix(while: { $0 != ":" })) }
        #expect(ranked.count == 7)
        #expect(ranked == ranked.sorted(), "tied projects are not in a fixed order: \(ranked)")
        #expect(ranked.first == "/p/project-0")
        #expect(first.evidence.first?.hasPrefix("/p/project-0:") == true, "\(first.evidence)")
    }

    @Test func theLargestMedianStillLeads() async throws {
        let card = try await heavyFinding([forecast("/p/alpha", median: 60_000), forecast("/p/beta", median: 90_000)])
        #expect(card.evidence.first?.contains("beta") == true, "\(card.evidence)")
    }
}
