import Testing
import Foundation
@testable import Herdway

/// Parsing of a Claude Code transcript: pricing honesty and skill attribution.
@Suite(.sandboxedWrites)
struct ClaudeTranscriptTests {
    private func write(_ lines: [String]) -> URL {
        let dir = TestSandbox.tempDirectory("session")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appending(path: "\(UUID().uuidString).jsonl")
        try? lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        return f
    }

    private func assistant(model: String, requestId: String, input: Int, output: Int, extra: String = "") -> String {
        """
        {"type":"assistant","sessionId":"s1","cwd":"/tmp/proj","timestamp":"2026-09-01T10:00:00.000Z","requestId":"\(requestId)"\(extra),"message":{"id":"m-\(requestId)","model":"\(model)","usage":{"input_tokens":\(input),"output_tokens":\(output),"cache_read_input_tokens":0,"cache_creation_input_tokens":0},"content":[]}}
        """
    }

    @Test func syntheticErrorMessagesDoNotMakeASessionUnpriced() throws {
        // Claude Code writes `<synthetic>` assistant turns (API errors, limit notices) with an all-zero usage
        // block. They must not turn a fully priced session into "n/a".
        let f = write([
            assistant(model: "claude-opus-5", requestId: "r1", input: 1000, output: 100),
            assistant(model: "<synthetic>", requestId: "r2", input: 0, output: 0),
        ])
        let rec = try #require(ClaudeTranscripts.parse(f))
        let expected = try #require(Pricing.cost(model: "claude-opus-5", input: 1000, output: 100, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0))
        #expect(rec.costEstimate != nil)
        #expect(abs((rec.costEstimate ?? 0) - expected) < 1e-9)
    }

    @Test func unknownModelThatSpentTokensReportsNoCost() throws {
        // A model missing from the price table must show n/a, not a partial total (README: "rather than a guess").
        let f = write([
            assistant(model: "claude-opus-5", requestId: "r1", input: 1000, output: 100),
            assistant(model: "some-unreleased-model", requestId: "r2", input: 5000, output: 900),
        ])
        let rec = try #require(ClaudeTranscripts.parse(f))
        #expect(rec.costEstimate == nil)
        #expect(rec.usage.input == 6000)   // usage is still counted
    }

    @Test func attributionSkillCountsRunsNotTurns() throws {
        // `attributionSkill` is stamped on every turn a skill produced; one run is one invocation, and a skill
        // that also has an explicit Skill tool call must not be counted twice.
        let attr = { (s: String) in ",\"attributionSkill\":\"\(s)\"" }
        let f = write([
            """
            {"type":"assistant","sessionId":"s1","cwd":"/tmp/proj","timestamp":"2026-09-01T10:00:00.000Z","requestId":"r0","message":{"id":"m0","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":1},"content":[{"type":"tool_use","id":"t1","name":"Skill","input":{"skill":"audio-voice"}}]}}
            """,
            assistant(model: "claude-opus-5", requestId: "r1", input: 10, output: 1, extra: attr("audio-voice")),
            assistant(model: "claude-opus-5", requestId: "r2", input: 10, output: 1, extra: attr("audio-voice")),
            assistant(model: "claude-opus-5", requestId: "r3", input: 10, output: 1, extra: attr("change-pipeline")),
            assistant(model: "claude-opus-5", requestId: "r4", input: 10, output: 1, extra: attr("change-pipeline")),
            assistant(model: "claude-opus-5", requestId: "r5", input: 10, output: 1),
            assistant(model: "claude-opus-5", requestId: "r6", input: 10, output: 1, extra: attr("change-pipeline")),
        ])
        let rec = try #require(ClaudeTranscripts.parse(f))
        #expect(rec.skillsInvoked["audio-voice"] == 1)       // Skill tool call and its run are the same invocation
        #expect(rec.skillsInvoked["change-pipeline"] == 2)   // two separate runs, six attributed turns
        #expect(rec.skillsInvoked.values.allSatisfy { $0 > 0 })
    }
}

@Suite(.sandboxedWrites)
struct RecordIdentityTests {
    private func server(name: String, sourceFile: String) -> MCPServerRecord {
        MCPServerRecord(agent: .claude, scope: .project, projectPath: "/tmp/proj", pluginId: nil, name: name, transport: .stdio, command: "x", args: [], envKeys: [],
                        unresolvedEnvVars: [], url: nil, headerKeys: [], enabled: true, enabledReason: nil, sourceFile: sourceFile, startupTimeoutSec: nil, toolTimeoutSec: nil,
                        toolAllowList: [], toolDenyList: [], resolvedCommand: nil, commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    @Test func sameServerNameInTwoFilesAreDistinctRows() {
        // Claude Code keeps `--scope local` servers in ~/.claude.json and `--scope project` ones in .mcp.json;
        // the same name in both is two rows, and identical ids would break table selection and bench results.
        let local = server(name: "github", sourceFile: "/Users/x/.claude.json")
        let shared = server(name: "github", sourceFile: "/tmp/proj/.mcp.json")
        #expect(local.id != shared.id)
    }
}

@Suite(.sandboxedWrites)
struct DirectoryWatcherScopeTests {
    @Test func eventsOutsideTheWatchedRootsAreIgnored() async {
        // ~/.claude.json is a file, so FSEvents watches the home folder for it; unrelated "skills"/"hooks"
        // folders elsewhere under home must not trigger a rescan.
        let home = TestSandbox.tempDirectory("watch")
        let agentHome = home.appending(path: ".claude")
        let unrelated = home.appending(path: "work/repo/hooks")
        try? FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: agentHome.appending(path: "skills/demo"), withIntermediateDirectories: true)
        let stateFile = home.appending(path: ".claude.json")
        FileManager.default.createFile(atPath: stateFile.path, contents: Data("{}".utf8))
        defer { try? FileManager.default.removeItem(at: home) }

        let hits = Counter()
        let watcher = DirectoryWatcher(paths: [agentHome.path, stateFile.path]) { hits.bump() }
        #expect(watcher.isRelevant([unrelated.appending(path: "pre-commit").path]) == false)
        #expect(watcher.isRelevant([home.appending(path: "Library/Caches/Foo/extensions/x").path]) == false)
        #expect(watcher.isRelevant([agentHome.appending(path: "skills/demo/SKILL.md").path]) == true)
        #expect(watcher.isRelevant([stateFile.path]) == true)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
    }
}

@Suite(.sandboxedWrites)
struct ShellTests {
    @Test func anInvalidWorkingDirectoryDoesNotRunInTheHostFolder() throws {
        let directory = TestSandbox.tempDirectory("shell-invalid-cwd")
        let marker = directory.appending(path: "ran.txt")
        let regularFile = directory.appending(path: "not-a-directory")
        try Data().write(to: regularFile)
        for cwd in [directory.appending(path: "missing").path, regularFile.path] {
            #expect(throws: (any Error).self) {
                _ = try Shell.runSync("/usr/bin/touch", [marker.path], cwd: cwd, env: [:], timeout: 2, stdin: nil)
            }
            #expect(!FS.exists(marker), "A refused working directory must prevent the command from starting")
        }
        let result = try Shell.runSync("/bin/pwd", [], cwd: directory.path, env: [:], timeout: 2, stdin: nil)
        #expect(result.succeeded)
        #expect(URL(fileURLWithPath: result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines))
            .resolvingSymlinksInPath() == directory.resolvingSymlinksInPath())
    }

    @Test func aChildThatDoesNotReadInputStillTimesOut() throws {
        let result = try Shell.runSync("/bin/sh", ["-c", "sleep 3 >/dev/null 2>&1; cat"], cwd: nil,
                                       env: ProcessInfo.processInfo.environment, timeout: 0.1,
                                       stdin: Data(repeating: 0x61, count: 1 << 20))
        #expect(result.timedOut)
        #expect(result.duration < 2, "stdin must not postpone the timeout: \(result.duration)s")
    }

    @Test func inputLargerThanAPipeBufferRoundTripsWithoutLosingBytes() throws {
        let input = Data((0..<(256 << 10)).map { UInt8($0 % 251) })
        let result = try Shell.runSync("/bin/cat", [], cwd: nil, env: ProcessInfo.processInfo.environment,
                                       timeout: 10, stdin: input)
        #expect(result.succeeded)
        #expect(result.stdout == input)
    }

    @Test func aChildCanCloseInputEarlyAndEmptyInputDeliversEOF() throws {
        let closed = try Shell.runSync("/bin/sh", ["-c", "exec 0<&-; sleep 0.1 >/dev/null 2>&1; printf done"],
                                       cwd: nil, env: ProcessInfo.processInfo.environment, timeout: 5,
                                       stdin: Data(repeating: 0x61, count: 1 << 20))
        #expect(closed.succeeded)
        #expect(closed.stdoutString == "done")
        let empty = try Shell.runSync("/bin/cat", [], cwd: nil, env: ProcessInfo.processInfo.environment,
                                      timeout: 5, stdin: Data())
        #expect(empty.succeeded && empty.stdout.isEmpty)
    }

    /// Six concurrent probes is exactly what `agentStatuses()` does at every scan; a blocking read per pipe
    /// starves the dispatch pool and used to return exit 0 with empty stdout.
    @Test func concurrentRunsAllCaptureTheirOutput() async throws {
        let expected = (0..<12).map { "herdway-shell-probe-\($0)" }
        let results = await withTaskGroup(of: (String, String).self, returning: [(String, String)].self) { group in
            for token in expected {
                group.addTask {
                    let r = try? await Shell.run("/bin/echo", [token], timeout: 20)
                    return (token, (r?.stdoutString ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
            var out: [(String, String)] = []
            for await r in group { out.append(r) }
            return out
        }
        #expect(results.count == expected.count)
        for (token, stdout) in results { #expect(stdout == token, "lost stdout for \(token)") }
    }

    @Test func capturesOutputLargerThanAPipeBuffer() async throws {
        // 512 KB overflows the 64 KB pipe buffer, so the reader has to accumulate across several wake-ups.
        let r = try #require(try? await Shell.run("/bin/dd", ["if=/dev/zero", "bs=1024", "count=512"], timeout: 30))
        #expect(r.stdout.count == 512 * 1024)
        #expect(r.status == 0)
    }
}

@Suite(.sandboxedWrites)
struct DiskAuditTests {
    @Test func eachPathIsMeasuredOnce() async {
        // ~/.local/share/opencode is walked as a data-directory root; it used to be walked a second time by a
        // special case, double-counting OpenCode's footprint and duplicating rows (DiskEntry.id is its path).
        let report = await DiskAudit().run(force: true)
        let paths = report.entries.map(\.path)
        #expect(paths.count == Set(paths).count, "duplicate disk entries: \(Dictionary(grouping: paths, by: { $0 }).filter { $0.value.count > 1 }.keys)")
    }
}

/// T1: sub-agent and workflow runs are indexed and rolled up onto the session that spawned them.
@Suite(.sandboxedWrites)
struct ChildRunTests {
    private func tree() -> URL {
        let root = TestSandbox.tempDirectory("children")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func assistant(_ model: String, _ rid: String, input: Int, output: Int, cacheRead: Int = 0, session: String, extra: String = "") -> String {
        """
        {"type":"assistant","sessionId":"\(session)","cwd":"/tmp/proj","timestamp":"2026-09-01T10:00:00.000Z","requestId":"\(rid)"\(extra),"message":{"id":"m-\(rid)","model":"\(model)","usage":{"input_tokens":\(input),"output_tokens":\(output),"cache_read_input_tokens":\(cacheRead),"cache_creation_input_tokens":0},"content":[]}}
        """
    }

    /// A child transcript stamps the PARENT's uuid in every record. Reading it as the child's own id would
    /// merge all of a session's runs into one record and destroy the rows.
    @Test func childKeepsItsOwnIdentityAndNamesItsParent() throws {
        let root = tree()
        let parent = "11111111-2222-3333-4444-555555555555"
        let dir = root.appending(path: "subagents")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appending(path: "agent-abc123.jsonl")
        try assistant("claude-opus-5", "r1", input: 100, output: 10, session: parent).write(to: f, atomically: true, encoding: .utf8)
        try #"{"agentType":"general-purpose","spawnDepth":1}"#.write(to: dir.appending(path: "agent-abc123.meta.json"), atomically: true, encoding: .utf8)

        let rec = try #require(ClaudeTranscripts.parse(f, child: .init(parentSessionId: parent, workflowRunId: nil)))
        #expect(rec.sessionId == "\(parent):agent-abc123")
        #expect(rec.parentSessionId == parent)
        #expect(rec.agentType == "general-purpose")
        #expect(rec.spawnDepth == 1)
        #expect(rec.isChild && rec.isSubagent)
        #expect(rec.resumeCommand == nil)          // a spawned run cannot be resumed
        #expect(rec.usage.input == 100)
    }

    @Test func aWorkflowFinishesWhenItsStructuredOutputIsAccepted() throws {
        let call = RecapFixtures.toolUse.replacingOccurrences(of: #""name":"Bash""#, with: #""name":"StructuredOutput""#)
        let result = RecapFixtures.toolResult.replacingOccurrences(of: "42 passing", with: "Structured output provided successfully")
        let workflow = ClaudeTranscripts.ChildContext(parentSessionId: "parent", workflowRunId: "wf_fixture")
        func session(_ lines: [String], child: ClaudeTranscripts.ChildContext?) throws -> SessionRecord {
            try #require(ClaudeTranscripts.parse(try RecapFixtures.write(lines), child: child))
        }
        let complete = try session([call, result], child: workflow)
        #expect(complete.lastTurnEnding?.kind == .finished)
        #expect(complete.lastTurnEnding?.record == 2)
        #expect(try session([call], child: workflow).lastTurnEnding == nil)
        #expect(try session([call, result.replacingOccurrences(of: #""is_error":false"#, with: #""is_error":true"#)], child: workflow).lastTurnEnding == nil)
        #expect(try session([call, result, RecapFixtures.toolUse], child: workflow).lastTurnEnding == nil)
        #expect(try session([call, result], child: nil).lastTurnEnding == nil)
    }

    /// The walk must take `agent-*.jsonl` only: a workflow directory also holds `journal.jsonl`, which has no
    /// usage, no cwd and no sessionId, so parsing it invents a zero-token session whose id collides with every
    /// other journal and whose project path decodes out of the `wf_…` folder name.
    @Test func theWalkTakesAgentTranscriptsOnly() throws {
        let projects = tree()
        let session = projects.appending(path: "-tmp-proj/aaaa1111-bbbb-2222-cccc-333333333333")
        let wf = session.appending(path: "subagents/workflows/wf_deadbeef")
        try FileManager.default.createDirectory(at: wf, withIntermediateDirectories: true)
        try "{}".write(to: wf.appending(path: "journal.jsonl"), atomically: true, encoding: .utf8)
        try "{}".write(to: wf.appending(path: "agent-a1.jsonl"), atomically: true, encoding: .utf8)
        // Call the production walk, not a hand-copied duplicate of its predicate: the test has to fail when
        // that predicate changes, which is the whole point of pinning it.
        let (found, depth) = ClaudeTranscripts.childTranscriptFiles(cutoff: .distantPast, root: projects)
        #expect(found.map(\.url.lastPathComponent).sorted() == ["agent-a1.jsonl"])
        #expect(found.allSatisfy { $0.context.parentSessionId == session.lastPathComponent })
        #expect(found.first?.context.workflowRunId == "wf_deadbeef")
        // The walk also reports the depth of what it stepped over, so a spawned run older than the window is
        // counted in the same population as the session that spawned it.
        #expect(depth.oldest != nil)
        #expect(depth.outsideWindow == 0)
        let (inWindow, laterDepth) = ClaudeTranscripts.childTranscriptFiles(cutoff: Date().addingTimeInterval(3600), root: projects)
        #expect(inWindow.isEmpty)
        #expect(laterDepth.outsideWindow == 1)
    }

    @Test func rollUpStampsParentsAndSurvivesGrandchildren() throws {
        func rec(_ id: String, parent: String?, tokens: Int, cost: Double?) -> SessionRecord {
            var r = SessionRecord(agent: .claude, sessionId: id, projectPath: "/tmp/proj", title: id, firstPrompt: "", startedAt: nil, endedAt: nil, models: ["claude-opus-5"],
                                  usage: TokenUsage(input: tokens, output: 0, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0, reasoning: 0), costEstimate: cost, turns: 1, userMessages: 0,
                                  toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                                  contextWindow: nil, transcriptPath: "/tmp/\(id).jsonl", transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: parent != nil, source: nil, resumeCommand: nil)
            r.parentSessionId = parent
            return r
        }
        let out = SessionIndexer.rollUpChildren([
            rec("root", parent: nil, tokens: 100, cost: 1),
            rec("kid1", parent: "root", tokens: 10, cost: 0.1),
            rec("kid2", parent: "root", tokens: 20, cost: 0.2),
            rec("grandkid", parent: "kid1", tokens: 5, cost: 0.05),
        ])
        let byId = Dictionary(uniqueKeysWithValues: out.map { ($0.sessionId, $0) })
        // The root carries its whole subtree: two children plus one grandchild.
        #expect(byId["root"]?.childCount == 3)
        #expect(byId["root"]?.childUsage.total == 35)
        #expect(abs((byId["root"]?.childCost ?? 0) - 0.35) < 1e-9)
        #expect(byId["root"]?.usageWithChildren.total == 135)
        #expect(abs((byId["root"]?.costWithChildren ?? 0) - 1.35) < 1e-9)
        // kid1 carries only its own grandchild; leaves carry nothing.
        #expect(byId["kid1"]?.childCount == 1 && byId["kid1"]?.childUsage.total == 5)
        #expect(byId["kid2"]?.childCount == 0 && byId["kid2"]?.childCost == nil)
    }

    /// A transcript encountered twice still produces one row, in its first position. Duplicated identities
    /// confuse the Sessions table and must not reappear just because the index contains a spawned run.
    @Test(arguments: [false, true])
    func rollUpEmitsEachIdentityOnceInInputOrder(_ withChild: Bool) throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let first = ActivityFixtures.record("first", at: now, tokens: 20)
        let root = ActivityFixtures.record("root", at: now, tokens: 100)
        var laterRoot = root
        laterRoot.title = "Later duplicate"
        laterRoot.usage.input = 999
        var records = [first, root, laterRoot]
        var expected = [first.id, root.id]
        if withChild {
            let child = ActivityFixtures.record("child", at: now, tokens: 7, parent: "root")
            var laterChild = child
            laterChild.usage.input = 700
            records += [child, laterChild]
            expected.append(child.id)
        }
        let out = SessionIndexer.rollUpChildren(records)
        #expect(out.map(\.id) == expected)
        #expect(out.count == Set(out.map(\.id)).count)
        let rolledRoot = try #require(out.first { $0.id == root.id })
        #expect(rolledRoot.title == root.title)
        #expect(rolledRoot.usage == root.usage)
        #expect(rolledRoot.childCount == (withChild ? 1 : 0))
        #expect(rolledRoot.childUsage.total == (withChild ? 7 : 0))
    }

    /// One unpriced descendant makes the whole subtree unpriced, the same rule `costEstimate` already uses:
    /// a partial total is worse than "n/a".
    @Test func oneUnpricedDescendantMakesTheSubtreeUnpriced() {
        func rec(_ id: String, parent: String?, cost: Double?) -> SessionRecord {
            var r = SessionRecord(agent: .claude, sessionId: id, projectPath: "/p", title: id, firstPrompt: "", startedAt: nil, endedAt: nil, models: [], usage: TokenUsage(),
                                  costEstimate: cost, turns: 1, userMessages: 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                                  firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil, transcriptPath: "/tmp/\(id)", transcriptBytes: 0, cliVersion: nil,
                                  gitBranch: nil, isSubagent: parent != nil, source: nil, resumeCommand: nil)
            r.parentSessionId = parent
            return r
        }
        let out = SessionIndexer.rollUpChildren([rec("root", parent: nil, cost: 1), rec("kid", parent: "root", cost: nil)])
        let root = out.first { $0.sessionId == "root" }
        #expect(root?.childCost == nil)
        #expect(root?.costWithChildren == nil)
    }

    /// A malformed parent chain must not make the roll-up spin.
    @Test func cyclesTerminate() {
        func rec(_ id: String, parent: String) -> SessionRecord {
            var r = SessionRecord(agent: .claude, sessionId: id, projectPath: "/p", title: id, firstPrompt: "", startedAt: nil, endedAt: nil, models: [], usage: TokenUsage(),
                                  costEstimate: 0, turns: 0, userMessages: 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                                  firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil, transcriptPath: "/tmp/\(id)", transcriptBytes: 0, cliVersion: nil,
                                  gitBranch: nil, isSubagent: true, source: nil, resumeCommand: nil)
            r.parentSessionId = parent
            return r
        }
        let out = SessionIndexer.rollUpChildren([rec("a", parent: "b"), rec("b", parent: "a")])
        #expect(out.count == 2)
    }
}

/// The totals shown with spawned runs folded in still honour the table's other sort columns.
@Suite struct SessionTotalSortTests {
    @Test(arguments: [false, true], [false, true])
    func secondaryTotalsSortByTheDisplayedValues(_ byCost: Bool, _ afterTitle: Bool) {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        func record(_ id: String, ownTokens: Int, totalTokens: Int, ownCost: Double, totalCost: Double,
                    secondsAgo: Double) -> SessionRecord {
            var record = ActivityFixtures.record(id, at: now.addingTimeInterval(-secondsAgo), tokens: ownTokens)
            record.title = "Shared title"
            record.childUsage = TokenUsage(input: totalTokens - ownTokens)
            record.childCount = 1
            record.costEstimate = ownCost
            record.childCost = totalCost - ownCost
            return record
        }
        var a: SessionRecord, b: SessionRecord, c: SessionRecord
        if byCost {
            // Every Tokens primary ties, while own cost and displayed cost rank in opposite directions.
            a = record("a", ownTokens: 100, totalTokens: 1_000, ownCost: 9, totalCost: 10, secondsAgo: 120)
            b = record("b", ownTokens: 100, totalTokens: 1_000, ownCost: 1, totalCost: 5, secondsAgo: 60)
            b.vendorCostUSD = 20
            c = record("c", ownTokens: 100, totalTokens: 1_000, ownCost: 5, totalCost: 20, secondsAgo: 0)
        } else {
            // Every Cost primary ties, while own tokens and displayed tokens rank in opposite directions.
            a = record("a", ownTokens: 900, totalTokens: 1_000, ownCost: 1, totalCost: 10, secondsAgo: 120)
            b = record("b", ownTokens: 100, totalTokens: 3_000, ownCost: 1, totalCost: 10, secondsAgo: 60)
            c = record("c", ownTokens: 500, totalTokens: 3_000, ownCost: 1, totalCost: 10, secondsAgo: 0)
        }
        for order in [SortOrder.forward, .reverse] {
            let primary = afterTitle
                ? KeyPathComparator(\SessionRecord.title)
                : byCost ? KeyPathComparator(\SessionRecord.usage.total) : KeyPathComparator(\SessionRecord.costEstimate)
            let secondary = byCost
                ? KeyPathComparator(\SessionRecord.costEstimate, order: order)
                : KeyPathComparator(\SessionRecord.usage.total, order: order)
            let sorts = [primary, secondary, KeyPathComparator(\SessionRecord.startedAt, order: .reverse)]
            for hide in [false, true] {
                let rows = SessionsView.rows([b, a, c], search: "", agent: nil, hideChildRuns: hide, sortOrder: sorts)
                let expected = hide
                    ? (order == .forward ? ["a", "c", "b"] : ["c", "b", "a"])
                    : (order == .forward ? ["b", "c", "a"] : ["a", "c", "b"])
                #expect(rows.map(\.sessionId) == expected,
                        "\(byCost ? "Cost" : "Tokens") secondary after \(afterTitle ? "Title" : "another total"), \(order), runs hidden: \(hide)")
            }
        }
    }

    @Test(arguments: [false, true])
    func equalTotalsUseSecondaryAndTertiarySortColumns(_ byCost: Bool) {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        func record(_ id: String, title: String, at: Date, tokens: Int = 100, cost: Double = 1) -> SessionRecord {
            var record = ActivityFixtures.record(id, at: at, tokens: tokens)
            record.title = title
            record.childUsage = TokenUsage(input: 900)
            record.childCount = 1
            record.costEstimate = cost
            record.childCost = 10 - cost
            return record
        }
        let zulu = record("zulu", title: "Zulu", at: now)
        let oldAlpha = record("old-alpha", title: "Alpha", at: now.addingTimeInterval(-120), cost: 8)
        let newAlpha = record("new-alpha", title: "Alpha", at: now.addingTimeInterval(-60), cost: 6)
        var largest = record("largest", title: "Zulu", at: now, tokens: 101, cost: 0.5)
        largest.vendorCostUSD = 11
        let records = [zulu, oldAlpha, largest, newAlpha]
        for order in [SortOrder.forward, .reverse] {
            let primary = byCost
                ? KeyPathComparator(\SessionRecord.costEstimate, order: order)
                : KeyPathComparator(\SessionRecord.usage.total, order: order)
            let sorts = [primary, KeyPathComparator(\SessionRecord.title),
                         KeyPathComparator(\SessionRecord.startedAt, order: .reverse)]
            let rows = SessionsView.rows(records, search: "", agent: nil, hideChildRuns: true, sortOrder: sorts)
            let expected = order == .forward
                ? ["new-alpha", "old-alpha", "zulu", "largest"]
                : ["largest", "new-alpha", "old-alpha", "zulu"]
            #expect(rows.map(\.sessionId) == expected)
        }
    }
}
