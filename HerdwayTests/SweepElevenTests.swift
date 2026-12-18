import Testing
import Foundation
import SQLite3
@testable import Herdway

// MARK: - A bench in a cancelled task

/// The launch ran inside the main window's `.task`, which SwiftUI cancels when that window closes — something a
/// person can do mid-launch, because the app lives on in the menu bar. The launch carried on in the cancelled
/// task and reached the automatic bench, where `MCPStdioClient.request` raced each reply against a `Task.sleep`
/// that a cancelled task ends at once:
///
/// - a server that answered came back as `CancellationError()`, which `MCPBench.run` records as a failed start
///   and `benchIsDue` does not retry for a day, so a healthy server was listed as failing until the next one;
/// - a server that never answered — the one the timeout exists for — held the request past that timeout for
///   good, and `isBenching` with it, so every later bench was refused until Herdway was quit.
///
/// Each outcome here comes from `firstOf`, which does not wait for the work it gives up on: a watchdog inside a
/// task group would itself wait for the hung request, and the defect would hang the suite instead of failing it.
@Suite(.sandboxedWrites)
struct CancelledBenchTests {
    /// A stdio server in a few lines of sh that answers every request like a healthy one.
    private func answering() throws -> URL {
        let url = TestSandbox.tempDirectory("mcp-cancel").appending(path: "answering.sh")
        try #"""
        while IFS= read -r line; do
          id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18","serverInfo":{"name":"fixture","version":"1"},"capabilities":{}}}\n' "$id" ;;
            *'"id":'*)
              printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[]}}\n' "$id" ;;
          esac
        done
        """#.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Reads every request and answers none.
    private func silent() throws -> URL {
        let url = TestSandbox.tempDirectory("mcp-cancel").appending(path: "silent.sh")
        try "cat > /dev/null\n".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Whichever comes first: `work`'s answer, run in a task cancelled before it starts, or the watchdog's.
    private func firstOf(_ seconds: Double, _ work: @escaping @Sendable () async -> String) async -> String {
        let once = FirstAnswer()
        return await withCheckedContinuation { (c: CheckedContinuation<String, Never>) in
            once.install(c)
            Task {
                withUnsafeCurrentTask { $0?.cancel() }
                once.answer(await work())
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                once.answer("still waiting after \(Int(seconds)) s")
            }
        }
    }

    private final class FirstAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String, Never>?
        func install(_ c: CheckedContinuation<String, Never>) { lock.withLock { continuation = c } }
        func answer(_ s: String) {
            let c = lock.withLock { () -> CheckedContinuation<String, Never>? in defer { continuation = nil }; return continuation }
            c?.resume(returning: s)
        }
    }

    private func request(to script: URL, timeout: TimeInterval) async -> String {
        let path = script.path
        return await firstOf(timeout + 10) {
            let client = MCPStdioClient(executable: "/bin/sh", args: [path], env: ProcessInfo.processInfo.environment, cwd: nil)
            do { try client.start() } catch { return "did not start: \(error)" }
            defer { client.stop() }
            do {
                _ = try await client.request("initialize", params: ["protocolVersion": "2025-06-18"], timeout: timeout)
                return "answered"
            } catch { return "threw \(type(of: error))" }
        }
    }

    @Test func aCancelledRequestToASilentServerStillEnds() async throws {
        let started = Date()
        let outcome = await request(to: try silent(), timeout: 3)
        #expect(outcome == "threw CancellationError", "\(outcome)")
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test func aCancelledRequestToAnAnsweringServerEndsAsCancelled() async throws {
        #expect(await request(to: try answering(), timeout: 3) == "threw CancellationError")
    }

    /// The same server, not cancelled, still answers: the change is only what a cancelled caller is told.
    @Test func anUncancelledRequestIsAnswered() async throws {
        let client = MCPStdioClient(executable: "/bin/sh", args: [try answering().path],
                                    env: ProcessInfo.processInfo.environment, cwd: nil)
        try client.start()
        defer { client.stop() }
        let reply = try await client.request("initialize", params: ["protocolVersion": "2025-06-18"], timeout: 5)
        #expect((reply["serverInfo"] as? [String: Any])?["name"] as? String == "fixture")
    }

    /// What reached the screen: a cancelled bench left the server with a failed result it had not earned.
    @MainActor @Test func aCancelledBenchRecordsNoFailure() async throws {
        let suite = TestSandbox.defaultsDomain()
        let defaults = TestDefaults.make(domain: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(ledger: FixLedger(file: TestSandbox.tempDirectory("ledger").appending(path: "l.json")),
                             preferences: Preferences(defaults: defaults))
        let server = MCPScanner.record(name: "fixture", fields: MCPFields(json: ["command": "/bin/sh", "args": [try answering().path]]),
                                       agent: .claude, scope: .user, projectPath: nil, pluginId: nil,
                                       sourceFile: "/nonexistent/.claude.json", enabled: true, enabledReason: nil)
        #expect(server.transport == .stdio && server.commandFound)
        let outcome = await firstOf(30) { @MainActor in
            await model.bench([server])
            return model.benchResults[server.id].map { $0.ok ? "ok" : "failed: \($0.error ?? "")" } ?? "not recorded"
        }
        #expect(outcome == "not recorded", "\(outcome)")
        #expect(!model.isBenching)
    }

    /// The root of it: the launch does not run in the window's task. A source lint, as for the menu bar's Quit
    /// (`InterfaceSweepTests`), because `bootstrap()` scans the real home and no test may run it.
    @Test func theLaunchDoesNotInheritTheWindowsCancellation() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Herdway/App/AppModel.swift")
        let (maybe, _) = GuardedIO.readString(file, deadline: 1.0)
        guard let text = maybe else {
            print("SKIP theLaunchDoesNotInheritTheWindowsCancellation: AppModel.swift could not be read from the test host")
            return
        }
        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        let start = try #require(code.range(of: "func bootstrap() async {"))
        let end = try #require(code.range(of: "private func launch() async {", range: start.upperBound..<code.endIndex))
        let body = code[start.upperBound..<end.lowerBound]
        #expect(body.contains("await Task { await self.launch() }.value"),
                "bootstrap() runs the launch in the task SwiftUI cancels when the window closes")
        #expect(!body.contains("refreshAll("), "the launch's work is back in bootstrap(), inside the window's task")
    }
}

// MARK: - A WAL store whose agent has quit

/// Stock SQLite — the copy Codex, Copilot CLI and Cursor bundle — deletes `-wal` and `-shm` when its last
/// connection closes cleanly. The system library then opens the file read-only and refuses the first statement
/// with SQLITE_CANTOPEN, so a store Herdway could read while its agent ran became unreadable the moment the agent
/// quit: Codex fell back to walking its rollouts, and OpenCode and Copilot sessions left the index.
@Suite(.sandboxedWrites)
struct QuitAgentStoreTests {
    /// A WAL-mode database with no sidecar files, the state a stock writer leaves behind.
    private func walDatabaseWithoutSidecars(in folder: String) throws -> URL {
        let dir = TestSandbox.tempDirectory("wal").appending(path: folder)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "store.db")
        var db: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE t(x); INSERT INTO t VALUES (42); PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        // The system library keeps the sidecars on close; a stock one removes them, after the checkpoint above.
        try? FileManager.default.removeItem(atPath: url.path + "-wal")
        try? FileManager.default.removeItem(atPath: url.path + "-shm")
        let header = try Data(contentsOf: url).prefix(20)
        #expect(header.count == 20 && header[18] == 2, "the fixture must be a WAL-mode file")
        return url
    }

    @Test func aWalStoreWithNoSidecarsIsStillRead() throws {
        let url = try walDatabaseWithoutSidecars(in: "plain")
        let rows = try SQLite.read(path: url.path, sql: "SELECT x FROM t").get()
        #expect(rows.first?["x"] as? Int == 42)
        #expect(!FileManager.default.fileExists(atPath: url.path + "-wal"), "a read-only read created a WAL file")
        #expect(!FileManager.default.fileExists(atPath: url.path + "-shm"), "a read-only read created a shared-memory file")
    }

    /// The fallback opens the file by URI, so a `?`, `#` or `%` in a folder name has to stay part of the path.
    @Test func aFolderNameThatLooksLikeAURIIsStillAPath() throws {
        let url = try walDatabaseWithoutSidecars(in: "odd?name#with%25signs")
        #expect(try SQLite.read(path: url.path, sql: "SELECT x FROM t").get().first?["x"] as? Int == 42)
    }
}

// MARK: - config.toml with Windows line endings

/// `TOMLEditor` splits on "\n", so each line of a CRLF file keeps its "\r". Removing an entry that ran to the
/// end of the file also removed the empty element after the last newline, and the line above was left ending in
/// a bare carriage return. Codex refuses the whole file over one — "carriage return must be followed by
/// newline", seen with Codex CLI 0.155.1 — while Herdway's own parser swallowed it inside the comment, so the
/// edit passed validation and "Enable for Codex" wrote a config Codex would not start with.
@Suite(.sandboxedWrites)
struct CRLFConfigTests {
    private func hasBareCarriageReturn(_ s: String) -> Bool { s.replacingOccurrences(of: "\r\n", with: "").contains("\r") }
    private func hasBareLineFeed(_ s: String) -> Bool { s.replacingOccurrences(of: "\r\n", with: "").contains("\n") }

    @Test func reEnablingTheLastSkillLeavesAConfigCodexCanRead() throws {
        let before = "model = \"gpt-5\"\r\n\r\n# Disabled skills\r\n[[skills.config]]\r\npath = \"/Users/x/.codex/skills/pdf/SKILL.md\"\r\nenabled = false\r\n"
        let after = CodexConfigEditor.skillEnabledEdit(before, path: "/Users/x/.codex/skills/pdf", enabled: true)
        #expect(after == "model = \"gpt-5\"\r\n\r\n# Disabled skills\r\n", "\(after.debugDescription)")
        #expect(!hasBareCarriageReturn(after))
        try CodexConfigEditor.validate(after)
    }

    /// The same entry with no final newline: the line before it ends the file, and must not end it bare.
    @Test func reEnablingInAFileWithNoFinalNewlineLeavesNoBareCarriageReturn() throws {
        let before = "model = \"gpt-5\"\r\n[[skills.config]]\r\npath = \"/Users/x/.codex/skills/pdf/SKILL.md\"\r\nenabled = false"
        let after = CodexConfigEditor.skillEnabledEdit(before, path: "/Users/x/.codex/skills/pdf", enabled: true)
        #expect(after == "model = \"gpt-5\"", "\(after.debugDescription)")
        try CodexConfigEditor.validate(after)
    }

    /// A value appended after the last line of a CRLF file with no final newline took the carriage return with
    /// it and ended the file bare; the edit was then refused, so the fix could not be applied at all.
    @Test func settingAKeyAfterTheLastLineKeepsTheLineBreakBetweenThem() throws {
        let after = TOMLEditor.set(key: "enabled", valueLiteral: "false", inTable: "mcp_servers.docs", text: "[mcp_servers.docs]\r\ncommand = \"x\"")
        #expect(after == "[mcp_servers.docs]\r\ncommand = \"x\"\r\nenabled = false", "\(after.debugDescription)")
        #expect(TOMLParser.parse(after).error == nil)
    }

    /// New lines in a CRLF file are CRLF lines, and no blank line is added because "\r\n" is one Character.
    @Test func appendedEntriesUseTheFilesOwnLineBreaks() {
        let after = TOMLEditor.appendArrayTable("skills.config", entries: [("path", "\"p\""), ("enabled", "false")], text: "model = \"x\"\r\n")
        #expect(after == "model = \"x\"\r\n\r\n[[skills.config]]\r\npath = \"p\"\r\nenabled = false\r\n", "\(after.debugDescription)")
        #expect(!hasBareLineFeed(after))
        let section = TOMLEditor.set(key: "max_context_tokens", valueLiteral: "7000", inTable: "skills", text: "model = \"x\"\r\n")
        #expect(section == "model = \"x\"\r\n\r\n[skills]\r\nmax_context_tokens = 7000\r\n", "\(section.debugDescription)")
    }

    /// The parser now says what Codex says, so `validate` refuses what Codex would refuse — and still reads.
    @Test func aBareCarriageReturnIsAnErrorEvenInAComment() {
        let doc = TOMLParser.parse("model = \"gpt-5\"\r\n# Disabled skills\r")
        #expect(doc.error?.contains("carriage return") == true, "\(doc.error ?? "no error")")
        #expect(doc["model"]?.string == "gpt-5", "what the file says is still read")
        #expect(TOMLParser.parse("model = \"gpt-5\"\r\n# Disabled skills\r\n").error == nil)
    }
}

// MARK: - Prices at a version boundary

/// A `-` after a table prefix used to continue the match whatever followed it. Claude separates minor versions
/// with a dash, so `claude-opus-5-5` — the model this Mac's Claude Code runs as of 2026-09-22 — was priced as
/// `claude-opus-5`, and a size or tier suffix borrowed the base model's row: `o3-pro` at `o3`'s rate is ten
/// times too cheap, `gpt-4.1-mini` at `gpt-4.1`'s five times too dear.
struct VersionBoundaryPricingTests {
    @Test func opusFiveFiveHasItsOwnPrice() throws {
        let p = try #require(Pricing.price(for: "claude-opus-5-5"))
        #expect(p.input == 4 && p.output == 20 && p.cacheRead == 0.2 && p.cacheWrite5m == 5 && p.cacheWrite1h == 8)
        #expect(Pricing.price(for: "claude-opus-5-5[1m]")?.input == 4)
        #expect(Pricing.price(for: "claude-opus-5")?.input == 5)
        #expect(!Pricing.matches("claude-opus-5-5", prefix: "claude-opus-5"), "a minor version is not a suffix")
    }

    @Test func aDateStampStillContinuesAMatchInEitherSpelling() {
        #expect(Pricing.matches("claude-haiku-4-5-20251001", prefix: "claude-haiku-4-5"))
        #expect(Pricing.price(for: "claude-haiku-4-5-20251001")?.input == 1)
        #expect(Pricing.matches("gpt-4.1-2025-04-14", prefix: "gpt-4.1"))
        #expect(Pricing.price(for: "gpt-4.1-2025-04-14")?.input == 2)
        #expect(Pricing.matches("claude-sonnet-4-5@20250929", prefix: "claude-sonnet-4-5"))
        #expect(Pricing.price(for: "gemini-3-pro-preview")?.input == 2, "a qualifier is the same model")
    }

    /// The rows are OpenAI's own figures, read from its pricing page on 2026-09-22.
    @Test func aTierSuffixIsAnotherModel() {
        #expect(Pricing.price(for: "o3-pro")?.input == 20)
        #expect(Pricing.price(for: "o3-mini")?.input == 1.1)
        #expect(Pricing.price(for: "o3")?.input == 2)
        #expect(Pricing.price(for: "gpt-4.1-mini")?.input == 0.4)
        #expect(Pricing.price(for: "gpt-4.1-nano")?.output == 0.4)
        // No published price, so no price: "n/a" rather than the base model's number.
        #expect(Pricing.price(for: "gemini-2.5-flash-lite") == nil)
        #expect(Pricing.price(for: "gpt-5.1-codex-max") == nil)
        #expect(Pricing.price(for: "claude-sonnet-5-1") == nil)
    }
}

// MARK: - A Claude Code branch is not its source again

/// `/branch` writes a new transcript that begins with a copy of every record of the conversation it branched
/// from — `{...record, sessionId: <branch>, forkedFrom: {sessionId, messageUuid}}` in Claude Code 2.1.280 — and
/// the copy keeps each record's `requestId`, `usage` and `timestamp`. Herdway read the copy as the branch's own.
@Suite(.sandboxedWrites)
struct ClaudeBranchTests {
    @Test func aBranchIsChargedOnlyForWhatItDidAfterBranching() throws {
        let dir = TestSandbox.tempDirectory("branch").appending(path: "projects/-tmp-p")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appending(path: "b1.jsonl")
        let forked = #""forkedFrom":{"sessionId":"s0","messageUuid":"u1"}"#
        let lines = [
            #"{"type":"user","sessionId":"b1","cwd":"/tmp/p","timestamp":"2026-09-01T10:00:00.000Z","parentUuid":null,"uuid":"c1",\#(forked),"message":{"role":"user","content":"Build the importer"}}"#,
            #"{"type":"assistant","sessionId":"b1","cwd":"/tmp/p","timestamp":"2026-09-01T10:00:05.000Z","parentUuid":"c1","uuid":"c2","requestId":"r1",\#(forked),"message":{"id":"m1","model":"claude-opus-5","stop_reason":"end_turn","usage":{"input_tokens":10,"cache_read_input_tokens":40000,"output_tokens":2000},"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}"#,
            #"{"type":"user","sessionId":"b1","cwd":"/tmp/p","timestamp":"2026-09-12T10:00:00.000Z","parentUuid":"c2","uuid":"n1","message":{"role":"user","content":"Try the other approach"}}"#,
            #"{"type":"assistant","sessionId":"b1","cwd":"/tmp/p","timestamp":"2026-09-12T10:00:05.000Z","parentUuid":"n1","uuid":"n2","requestId":"r2","message":{"id":"m2","model":"claude-opus-5","stop_reason":"end_turn","usage":{"input_tokens":5,"cache_read_input_tokens":42000,"output_tokens":300},"content":[{"type":"text","text":"Done"}]}}"#,
        ]
        try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let r = try #require(ClaudeTranscripts.parse(f))
        #expect(r.usage == TokenUsage(input: 5, output: 300, cacheRead: 42_000), "\(r.usage)")
        #expect(r.turns == 1 && r.userMessages == 1)
        #expect(r.toolCalls.isEmpty, "the source's Bash call was charged to the branch")
        #expect(r.firstPrompt == "Try the other approach")
        #expect(r.startedAt == ClaudeTranscripts.date("2026-09-12T10:00:00.000Z"), "dated to the source's first message")
        #expect(r.firstTurnContextTokens == nil, "a branch's first request is not a startup")
        let expected = try #require(Pricing.cost(model: "claude-opus-5", input: 5, output: 300, cacheRead: 42_000, cacheWrite5m: 0, cacheWrite1h: 0))
        #expect(abs((r.costEstimate ?? 0) - expected) < 1e-9)
        #expect(r.projectPath == "/tmp/p")
        #expect(r.branchedFrom == SessionOrigin(agent: .claude, sessionID: "s0", messageID: "u1"))
        #expect(SessionRelationships.build([r]).branches["claude|s0"] == [r.id])
    }

    /// A branch with nothing of its own yet is dated where it branched rather than left undated.
    @Test func aBranchWithNothingOfItsOwnIsDatedAtTheBranch() throws {
        let dir = TestSandbox.tempDirectory("branch-empty").appending(path: "projects/-tmp-p")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appending(path: "b2.jsonl")
        try #"{"type":"user","sessionId":"b2","cwd":"/tmp/p","timestamp":"2026-09-01T10:00:00.000Z","parentUuid":null,"forkedFrom":{"sessionId":"s0","messageUuid":"u1"},"message":{"role":"user","content":"Build"}}"#
            .write(to: f, atomically: true, encoding: .utf8)
        let r = try #require(ClaudeTranscripts.parse(f))
        #expect(r.usage == TokenUsage() && r.turns == 0)
        #expect(r.startedAt == ClaudeTranscripts.date("2026-09-01T10:00:00.000Z"))
    }
}

// MARK: - Codex forks, copied metadata and a context-window reset

@Suite(.sandboxedWrites)
struct CodexLineageTests {
    private func counter(_ at: String, total: (Int, Int, Int, Int), last: (Int, Int, Int, Int)) -> String {
        func u(_ v: (Int, Int, Int, Int)) -> String {
            #"{"input_tokens":\#(v.0),"cached_input_tokens":\#(v.1),"output_tokens":\#(v.2),"reasoning_output_tokens":\#(v.3),"total_tokens":\#(v.0 + v.2)}"#
        }
        return #"{"timestamp":"\#(at)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":\#(u(total)),"last_token_usage":\#(u(last)),"model_context_window":272000}}}"#
    }
    private func call(_ at: String, _ name: String, _ id: String) -> String {
        #"{"timestamp":"\#(at)","type":"response_item","payload":{"type":"function_call","name":"\#(name)","call_id":"\#(id)","arguments":"{}"}}"#
    }
    private func userMessage(_ at: String, _ text: String) -> String {
        #"{"timestamp":"\#(at)","type":"event_msg","payload":{"type":"user_message","message":"\#(text)"}}"#
    }
    private func write(_ lines: [String], _ name: String) throws -> URL {
        let f = TestSandbox.tempDirectory("codex-lineage").appending(path: "rollout-\(name).jsonl")
        try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        return f
    }
    private func record(_ f: URL, id: String) throws -> SessionRecord {
        var t = RoundFourFixtures.thread(f, id: id, title: "A fork")
        t.model = "gpt-5.5"
        return try #require(CodexSessions.record(for: t))
    }
    // The source spent 2,040,000 tokens; the fork's own turn 305,000 (300K in, 200K of them cached, 5K out).
    private let sourceTotal = (2_000_000, 1_500_000, 40_000, 10_000)
    private let ownTurn = (300_000, 200_000, 5_000, 1_000)
    private var forkTotal: (Int, Int, Int, Int) { (2_300_000, 1_700_000, 45_000, 11_000) }

    /// `/fork` copies the source's items into the new rollout, `token_count` events included, and seeds the
    /// fork's counter from the last of them. Herdway read `parent_thread_id` alone, which a fork leaves unset.
    @Test func aCopiedForkIsChargedOnlyItsOwnTurns() throws {
        let f = try write([
            #"{"timestamp":"2026-09-08T03:00:00.000Z","type":"session_meta","payload":{"id":"fork","forked_from_id":"source","cwd":"/tmp/p","timestamp":"2026-09-08T03:00:00.000Z"}}"#,
            userMessage("2026-09-08T03:00:00.200Z", "Refactor the parser"),
            call("2026-09-08T03:00:00.300Z", "shell", "c1"),
            counter("2026-09-08T03:00:00.400Z", total: sourceTotal, last: (100_000, 90_000, 2_000, 500)),
            userMessage("2026-09-08T03:05:00.000Z", "Now try it another way"),
            call("2026-09-08T03:05:10.000Z", "apply_patch", "c2"),
            counter("2026-09-08T03:06:00.000Z", total: forkTotal, last: ownTurn),
        ], "copied-fork")
        let r = try record(f, id: "fork")
        #expect(r.usage.total == 305_000, "\(r.usage)")
        #expect(r.usage.cacheRead == 200_000 && r.usage.output == 5_000)
        #expect(r.toolCalls == ["apply_patch": 1], "the source's shell call was charged to the fork")
        #expect(r.userMessages == 1)
        #expect(!r.isChild, "a fork is a thread of its own, not a run its source spawned")
        #expect(r.replayedTokens == 2_040_000)
        #expect(r.branchedFrom == SessionOrigin(agent: .codex, sessionID: "source"))
        #expect(SessionRelationships.build([r]).branches["codex|source"] == [r.id])
    }

    /// A fork that references its source (`ForkPersistence::Referenced`) copies nothing, but its counter is seeded
    /// from the source's all the same, so its first counter is the source's total plus its own first turn.
    @Test func aReferencedForkIsChargedOnlyItsOwnTurns() throws {
        let f = try write([
            #"{"timestamp":"2026-09-08T03:00:00.000Z","type":"session_meta","payload":{"id":"fork2","forked_from_id":"source","cwd":"/tmp/p","timestamp":"2026-09-08T03:00:00.000Z","history_mode":"paginated"}}"#,
            userMessage("2026-09-08T03:05:00.000Z", "Carry on"),
            counter("2026-09-08T03:06:00.000Z", total: forkTotal, last: ownTurn),
        ], "referenced-fork")
        let r = try record(f, id: "fork2")
        #expect(r.usage.total == 305_000)
        #expect(r.branchedFrom == SessionOrigin(agent: .codex, sessionID: "source"))
    }

    /// Only the first `session_meta` is the rollout's own; a spawned child's replayed prefix carries its parent's.
    @Test func aChildKeepsItsOwnStartAndFolder() throws {
        let f = try write([
            #"{"timestamp":"2026-09-21T15:00:00.000Z","type":"session_meta","payload":{"id":"child","parent_thread_id":"parent","cwd":"/tmp/child","timestamp":"2026-09-21T15:00:00.000Z"}}"#,
            #"{"timestamp":"2026-09-21T15:00:00.100Z","type":"session_meta","payload":{"id":"parent","cwd":"/tmp/parent","timestamp":"2026-09-02T08:00:00.000Z"}}"#,
            counter("2026-09-21T15:10:00.000Z", total: (1000, 0, 10, 0), last: (1000, 0, 10, 0)),
        ], "child-meta")
        let r = try record(f, id: "child")
        #expect(r.startedAt == ISO8601DateFormatter().date(from: "2026-09-21T15:00:00Z"), "\(String(describing: r.startedAt))")
        #expect(r.projectPath == "/tmp/child")
        #expect(r.branchedFrom == nil)
        #expect(SessionRelationships.parent(of: r)?.recordID == "codex|parent")
        #expect(SessionRelationships.build([r]).runs["codex|parent"] == [r.id])
    }

    /// Past the context window Codex rewrites the counter as zeroes with `total_tokens` at the window and counts
    /// on from zero. Below the window the total goes up, so a restart test on the total alone missed it.
    @Test func aContextWindowResetIsARestart() {
        let before = CodexSessions.CounterReading(input: 150_000, cached: 100_000, output: 3_000, total: 153_000)
        let reset = CodexSessions.CounterReading(total: 272_000)
        let after = CodexSessions.CounterReading(input: 100_000, cached: 60_000, output: 1_000, total: 101_000)
        let earlier = CodexSessions.restarts([before, reset, after], afterReplayedPrefix: 0)
        #expect(earlier.input == 150_000 && earlier.cached == 100_000 && earlier.output == 3_000, "\(earlier)")
    }
}

// MARK: - A failed bench keeps what the server said

/// `stderrTail` was read only after every request had succeeded, so a server that failed — the one case the
/// Doctor quotes it for, as the evidence under "MCP server failed to start" — always left it empty.
@Suite(.sandboxedWrites)
struct FailedBenchEvidenceTests {
    @Test func aServerThatNeverAnswersKeepsItsStderr() async throws {
        let script = TestSandbox.tempDirectory("mcp-stderr").appending(path: "oauth.sh")
        try "printf 'Error: waiting for OAuth login in the browser\\n' >&2\ncat > /dev/null\n".write(to: script, atomically: true, encoding: .utf8)
        let server = MCPScanner.record(name: "fixture", fields: MCPFields(json: ["command": "/bin/sh", "args": [script.path]]),
                                       agent: .claude, scope: .user, projectPath: nil, pluginId: nil,
                                       sourceFile: "/nonexistent/.claude.json", enabled: true, enabledReason: nil)
        let result = await MCPBench.run(server, timeout: 2)
        #expect(!result.ok)
        #expect(result.error?.contains("timed out") == true, "\(result.error ?? "no error")")
        #expect(result.stderrTail.contains("waiting for OAuth login"), "\(result.stderrTail.debugDescription)")
    }
}

// MARK: - A Codex key only a newer Codex reads

/// codex-rs added `skills.max_context_tokens` in 0.149.0; 0.148.0, the CLI release this Mac carries, ignores it.
/// The gate was 0.120, so the Doctor offered the key to builds that ignore it and the forecast budgeted with it.
@Suite(.sandboxedWrites)
struct CodexBudgetKeyVersionTests {
    @Test func theKeyIsReadFromOneFortyNine() {
        #expect(!ContextForecaster.codexReadsSkillsMaxContextTokens(version: "0.148.0"))
        #expect(!ContextForecaster.codexReadsSkillsMaxContextTokens(version: "0.120.0"))
        #expect(ContextForecaster.codexReadsSkillsMaxContextTokens(version: "0.149.0"))
        #expect(ContextForecaster.codexReadsSkillsMaxContextTokens(version: "0.155.0-alpha.9"))
        #expect(ContextForecaster.codexReadsSkillsMaxContextTokens(version: nil), "an unreadable version keeps the key")
    }

    @Test func theForecastBudgetsWithTheKeyOnlyWhereCodexReadsIt() {
        let dir = TestSandbox.tempDirectory("codex-key-version")
        func items(_ version: String?) -> ContextForecaster.ProjectItems {
            var cache = ContextForecaster.FileTokenCache()
            return ContextForecaster.projectItems(
                agent: .codex, project: "/fixture/p", inv: Inventory(), bench: [:],
                claude: ClaudeConfig(home: dir, userSettingsPath: dir.appending(path: "settings.json").path, userSettings: [:]),
                codex: CodexConfig(home: dir, configPath: dir.appending(path: "config.toml").path, text: "[skills]\nmax_context_tokens = 7000\n"),
                claudeWindow: 200_000, codexWindow: 272_000, codexSkillWindow: 272_000, codexVersion: version, cache: &cache)
        }
        #expect(items("0.149.0").budgetChars == 7_000)
        let old = items("0.148.0")
        #expect(old.budgetChars == 5_440, "2 % of the 272K window, whatever the file says")
        #expect(old.budgetSource.contains("reads it only from 0.149.0"), "\(old.budgetSource)")
    }

    /// The Codex that runs sessions is the one that wrote the newest thread, not necessarily the CLI on PATH.
    @Test func theNewestThreadsBuildIsTheOneThatCounts() {
        func thread(_ id: String, version: String?, hoursAgo: Double) -> SessionRecord {
            var r = SessionRecord(agent: .codex, sessionId: id, projectPath: "/p", title: id, firstPrompt: "", startedAt: nil,
                                  endedAt: Date().addingTimeInterval(-hoursAgo * 3600), models: [], usage: TokenUsage(), costEstimate: nil,
                                  turns: 0, userMessages: 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:],
                                  commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                                  transcriptPath: "/t/\(id)", transcriptBytes: 0, cliVersion: version, gitBranch: nil, isSubagent: false,
                                  source: nil, resumeCommand: nil)
            r.cliVersion = version
            return r
        }
        let sessions = [thread("old", version: "0.148.0", hoursAgo: 30), thread("new", version: "0.155.0-alpha.9", hoursAgo: 1)]
        #expect(ContextForecaster.codexSessionVersion(sessions: sessions, installed: "0.148.0") == "0.155.0-alpha.9")
        #expect(ContextForecaster.codexSessionVersion(sessions: [], installed: "0.148.0") == "0.148.0")
    }
}

// MARK: - A link is moved to the Trash, not what it points at

@Suite(.sandboxedWrites)
struct LinkTrashPlanTests {
    /// `FS.exists` follows a link, so a dangling one — what the Doctor's broken-symlink finding offers to trash —
    /// read as already gone: "Nothing would change", Apply greyed out, and the finding back on every scan.
    @Test func aDanglingLinkCanBeMovedToTheTrash() throws {
        let dir = TestSandbox.tempDirectory("dangling")
        let link = dir.appending(path: "pdf")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/nonexistent/herdway-fixture/pdf")
        #expect(FixPlanner.isPresent(link))
        let plan = try FixPlanner.plan(FixAction(label: "Move link to Trash", kind: .trash(path: link.path), destructive: true), finding: nil)
        #expect(plan.trash.first?.exists == true)
        #expect(!plan.changesNothing, "the sheet would say nothing changes and grey out Apply")
    }

    /// Only the link moves, so neither the folder behind it nor that folder's size is what the sheet describes.
    @Test func aLinkToAFolderIsNotSizedAsTheFolder() throws {
        let dir = TestSandbox.tempDirectory("link-to-folder")
        let target = dir.appending(path: "real")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 64_000).write(to: target.appending(path: "blob"))
        let link = dir.appending(path: "shared")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
        let plan = try FixPlanner.plan(FixAction(label: "Move to Trash", kind: .trash(path: link.path), destructive: true), finding: nil)
        let item = try #require(plan.trash.first)
        #expect(item.exists && !item.isDirectory && item.bytes == 0, "\(item)")
    }
}

// MARK: - `claude mcp remove` names the file the server is in

/// Local-scope servers (a project's entry in `~/.claude.json`) and shared ones (the project's `.mcp.json`) are both
/// recorded under `.project`, and the inspector's copyable command said `--scope project` for both — which is
/// the committed `.mcp.json`.
struct ClaudeRemoveCommandTests {
    @Test func eachScopeGetsItsOwnFlag() {
        let servers = MCPScanner.claudeProjectServers(project: "/p", entry: ["mcpServers": ["github": ["command": "x"]]],
                                                      stateFile: "/Users/me/.claude.json", settings: [],
                                                      mcpJson: (path: "/p/.mcp.json", servers: ["docs": ["command": "y"]]))
        let local = servers.first { $0.name == "github" }, shared = servers.first { $0.name == "docs" }
        #expect(local?.isClaudeLocalScope == true && shared?.isClaudeLocalScope == false)
        #expect(local?.claudeRemoveCommand == "claude mcp remove github --scope local")
        #expect(shared?.claudeRemoveCommand == "claude mcp remove docs --scope project")
        let user = MCPScanner.fromJSONMap(["ctx": ["command": "z"]], agent: .claude, scope: .user, projectPath: nil, pluginId: nil, sourceFile: "/Users/me/.claude.json")
        #expect(user.first?.claudeRemoveCommand == "claude mcp remove ctx --scope user")
        for scope in [ConfigScope.plugin, .enterprise] {
            let s = MCPScanner.fromJSONMap(["m": ["command": "z"]], agent: .claude, scope: scope, projectPath: nil, pluginId: "p@m", sourceFile: "/x/.mcp.json")
            #expect(s.first?.claudeRemoveCommand == nil, "the CLI cannot remove a \(scope) server")
        }
    }
}

// MARK: - Code on a hook's command line is not a script

/// After an interpreter, the first non-flag argument was taken as the script, and for `bash -c '…'` that is the
/// inline code itself — one quoted token with a `/` in it, joined to the project path — so a hook whose script
/// was present and executable drew a high-severity "Hook script missing".
struct InlineHookCodeTests {
    private func script(_ command: String) -> String? {
        HookScanner.analyze(command: command, projectPath: "/tmp/proj", pluginId: nil, file: "/tmp/proj/.claude/settings.json").1
    }

    @Test func inlineCodeNamesNoScript() {
        #expect(script("bash -c 'cd \"$CLAUDE_PROJECT_DIR\" && ./scripts/lint.sh'") == nil)
        #expect(script("bash -lc './scripts/lint.sh --fix'") == nil)
        #expect(script("python3 -c \"import sys; print(sys.argv[0].split('/'))\"") == nil)
        #expect(script("python3 -m tools.hooks.check") == nil)
        #expect(script("node -e \"require('./x/y')\"") == nil)
        #expect(script("jq -r '.tool_input.path | split(\"/\") | last'") == nil)
        #expect(script("npx @acme/hook-runner --strict") == nil)
    }

    @Test func aScriptIsStillFound() {
        #expect(script("bash .claude/hooks/check.sh") == "/tmp/proj/.claude/hooks/check.sh")
        #expect(script("python3 -u /opt/hooks/check.py --strict") == "/opt/hooks/check.py")
        #expect(script("bash .claude/hooks/check.sh -c") == "/tmp/proj/.claude/hooks/check.sh", "a flag after the script is the script's own")
        #expect(script("jq -f /opt/hooks/filter.jq") == "/opt/hooks/filter.jq")
        #expect(script("\"/Users/me/My Hooks/check.sh\"") == "/Users/me/My Hooks/check.sh", "a path with spaces is still a path")
    }
}

// MARK: - A project's local opt-out of a plugin

/// Each settings file was treated as a project of its own, and "any project enables it" then let the committed
/// `settings.json`'s `true` overwrite the `false` in `settings.local.json` beside it — the opt-out Claude Code
/// itself recommends. The plugin read as enabled and its servers were benched.
struct PluginLocalOptOutTests {
    @Test func settingsLocalWinsWithinItsOwnProject() {
        let project = (path: "/p", settings: [["enabledPlugins": ["plug@mkt": false]] as [String: Any],
                                              ["enabledPlugins": ["plug@mkt": true]] as [String: Any]])
        let e = PluginScanner.claudeEnablement(user: [:], projects: [project])
        #expect(e["plug@mkt"]?.0 == false, "\(String(describing: e["plug@mkt"]))")
        // Across projects, any one that enables it still does.
        let other = (path: "/q", settings: [["enabledPlugins": ["plug@mkt": true]] as [String: Any]])
        #expect(PluginScanner.claudeEnablement(user: [:], projects: [project, other])["plug@mkt"]?.0 == true)
    }
}

// MARK: - Variables Claude Code sets itself

/// Claude Code exports every settings file's `env` block before it expands a server's config, and only the
/// login shell's environment was checked, so a token defined there drew "Unset environment variables … probably
/// fail its first call".
struct SettingsEnvironmentTests {
    private let variable = "HERDWAY_FIXTURE_TOKEN_9F3A"

    @Test func aVariableFromTheSettingsEnvBlockIsSet() {
        let entry: [String: Any] = ["mcpServers": ["api": ["command": "x", "env": ["TOKEN": "${\(variable)}"]] as [String: Any]]]
        let without = MCPScanner.claudeProjectServers(project: "/p", entry: entry, stateFile: "/Users/me/.claude.json", settings: [], mcpJson: nil)
        #expect(without.first?.unresolvedEnvVars == [variable], "the fixture must reference a variable no login shell sets")
        let with = MCPScanner.claudeProjectServers(project: "/p", entry: entry, stateFile: "/Users/me/.claude.json",
                                                   settings: [["env": [variable: "abc"]]], mcpJson: nil)
        #expect(with.first?.unresolvedEnvVars.isEmpty == true)
        #expect(with.first?.issues.contains { $0.hasPrefix("Environment variables not set") } == false)
    }
}

// MARK: - A skill shared through a symlink is one copy

@Suite(.sandboxedWrites)
struct SymlinkedSkillCopyTests {
    private func skill(_ path: String, agent: AgentKind, bytes: Int64 = 1_000) -> SkillRecord {
        SkillRecord(agent: agent, scope: .user, visibleTo: [agent], projectPath: nil, pluginId: nil, name: "deploy",
                    directoryName: "deploy", description: "d", whenToUse: nil, path: path, skillFilePath: path + "/SKILL.md",
                    directoryBytes: bytes, fileCount: 1, skillFileBytes: 10, bodyTokensEstimate: 1, descriptionTokensEstimate: 1,
                    frontmatter: [:], disableModelInvocation: false, userInvocable: true, allowedTools: [], model: nil,
                    contextMode: nil, paths: [], scriptFiles: [], binaryFiles: [], isSymlink: false, symlinkTarget: nil,
                    isGitRepo: false, gitRemote: nil, hasHashManifest: false, contentHash: "same", modified: nil,
                    usageCount: 0, lastUsed: nil, enabledState: .enabled, issues: [], security: SecuritySummary(), frontmatterError: nil)
    }

    /// The finding's own remedy is "keep one copy and symlink the other"; done, it was still reported.
    @Test func aSymlinkedCopyIsNotADuplicate() async throws {
        let root = TestSandbox.tempDirectory("skill-link")
        let real = root.appending(path: "claude/skills/deploy")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try "---\nname: deploy\ndescription: d\n---\n".write(to: real.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        let shared = root.appending(path: "agents/skills")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let link = shared.appending(path: "deploy")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: real.path)
        let copy = root.appending(path: "codex/skills/deploy")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)

        func duplicates(_ skills: [SkillRecord]) async -> [DoctorFinding] {
            var inv = Inventory(); inv.skills = skills
            return await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport(),
                                                 environment: [:], autoBench: false).filter { $0.id.hasPrefix("skill.dup.") }
        }
        let linked = [skill(real.path, agent: .claude), skill(link.path, agent: .cursor)]
        #expect(await duplicates(linked).isEmpty, "a folder and a link to it were reported as two installs")
        #expect(await duplicates([skill(real.path, agent: .claude), skill(copy.path, agent: .codex)]).count == 1, "two real copies still are")
        #expect(SkillGrouping.group(linked).first?.directoryBytes == 1_000, "the folder was counted once per path that reaches it")
    }
}

// MARK: - Numbers written the way they read

/// `JSONSerialization` writes seventeen significant digits on current macOS, so "Raise budget to 4%" wrote
/// `0.040000000000000001`, and a whole-file render rewrote every fraction in the file the same way.
@Suite(.sandboxedWrites)
struct ShortestNumberTests {
    @Test func aFractionIsWrittenInItsShortestForm() {
        #expect(OrderedJSON.scalar(NSNumber(value: 0.04)) == "0.04")
        #expect(OrderedJSON.scalar(NSNumber(value: 0.1)) == "0.1")
        #expect(OrderedJSON.scalar(NSNumber(value: 3.0)) == "3", "a whole number keeps its integer form")
        #expect(OrderedJSON.scalar(NSNumber(value: 42)) == "42")
        #expect(OrderedJSON.scalar(NSNumber(value: true)) == "true")
    }

    @Test func raisingTheBudgetWritesTheNumberShown() throws {
        let file = TestSandbox.tempDirectory("budget-004").appending(path: "settings.json")
        try "{\n  \"temperature\": 0.1,\n  \"model\": \"opus\"\n}\n".write(to: file, atomically: true, encoding: .utf8)
        let planned = try ClaudeSettingsEditor.planSet(file: file.path, key: "skillListingBudgetFraction", jsonValue: "0.04")
        let text = try #require(planned.first?.renderedText)
        #expect(text.contains("\"skillListingBudgetFraction\": 0.04"), "\(text)")
        #expect(!text.contains("0000000"), "\(text)")
        #expect(text.contains("\"temperature\": 0.1"), "a number the edit did not touch was rewritten: \(text)")
    }
}

// MARK: - `ps` as a Finder-launched app runs it

/// An app opened from Finder or the Dock has no `LANG`, and in the C locale `ps` rewrites every byte above 127,
/// so a server under a non-ASCII path never matched its process.
struct PSLocaleTests {
    @Test func nonASCIIArgumentsSurviveAnEmptyEnvironment() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = ["-e", "sleep 20", "/Users/x/项目/server.js"]
        try p.run()
        defer { p.terminate() }
        Thread.sleep(forTimeInterval: 0.3)
        func args(_ env: [String: String]) throws -> String {
            try Shell.runSync("/bin/ps", ["-o", "args=", "-p", String(p.processIdentifier)], cwd: nil, env: env, timeout: 5, stdin: nil).stdoutString
        }
        #expect(try args([:]).contains("M-"), "the fixture must reproduce the C locale's escaping")
        let fixed = try args(ProcessMonitor.psEnvironment([:]))
        #expect(fixed.contains("/Users/x/项目/server.js"), "\(fixed)")
    }
}

// MARK: - A folder is not a program

struct WhichTests {
    @Test func aDirectoryIsNotFoundAsACommand() {
        #expect(LoginEnvironment.shared.which("") == nil, "an empty command resolved to the first folder on PATH")
        #expect(LoginEnvironment.shared.which("   ") == nil)
        #expect(LoginEnvironment.shared.which("/usr/bin") == nil)
        #expect(LoginEnvironment.shared.which("/bin/sh") == "/bin/sh")
    }
}

// MARK: - What `git status` said

/// Its output alone was read, so a status that failed printed nothing and was reported as a clean tree.
struct SkillVerifyTests {
    @Test func aFailedStatusIsNotACleanTree() {
        let failed = ShellResult(status: 128, stdout: Data(), stderr: Data("fatal: not a git repository (or any of the parent directories): .git\n".utf8), timedOut: false, duration: 0.01)
        #expect(SkillInspector.gitIntegrity(failed) == "git could not check this folder: fatal: not a git repository (or any of the parent directories): .git")
        #expect(SkillInspector.gitIntegrity(nil) == "git could not be run to check this folder")
        let timedOut = ShellResult(status: 15, stdout: Data(), stderr: Data(), timedOut: true, duration: 10)
        #expect(SkillInspector.gitIntegrity(timedOut) == "git could not check this folder: timed out")
        #expect(SkillInspector.gitIntegrity(ShellResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false, duration: 0)) == "Working tree clean")
        #expect(SkillInspector.gitIntegrity(ShellResult(status: 0, stdout: Data(" M SKILL.md\n".utf8), stderr: Data(), timedOut: false, duration: 0)) == "1 local change vs the git checkout")
    }

    /// Plain `git status` refreshes the index as it goes: a write to the user's checkout from a read-only pane.
    @Test func theStatusTakesNoLock() {
        #expect(SkillInspector.gitStatusArguments.first == "--no-optional-locks")
    }
}

// MARK: - Windows that have reset are still cached

struct ExpiredQuotaCopyTests {
    @Test func theCardDoesNotSayNothingIsCached() {
        let copy = QuotaEmptyCopy.make(installed: [.codex], isScanning: false, expiredWindows: 2)
        #expect(copy.title == "Every cached window has reset")
        #expect(!ScanCopy.emptyClaims.contains { copy.title.contains($0) }, "the title claims nothing is cached")
        #expect(copy.usageAgents == [.codex])
        #expect(QuotaEmptyCopy.make(installed: [.codex], isScanning: false, expiredWindows: 1).title == "The cached window has reset")
        #expect(QuotaEmptyCopy.make(installed: [.codex], isScanning: false).title == "No quota cached yet")
    }
}

// MARK: - Switches compare like with like

struct SwitchComparisonTests {
    private func record(_ id: String, model: String, effort: [String: Int], turns: Int, child: Bool) -> SessionRecord {
        var r = SessionRecord(agent: .claude, sessionId: id, projectPath: "/p", title: id, firstPrompt: "", startedAt: Date(), endedAt: Date(),
                              models: [model], usage: TokenUsage(input: 10), costEstimate: 0.01, turns: turns, userMessages: 1,
                              toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                              firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id)",
                              transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: child, source: nil, resumeCommand: nil)
        r.effortByLevel = effort
        if child { r.parentSessionId = "root" }
        return r
    }

    /// The pin was looked up for the model most turns ran on across every record, spawned Explore runs on Haiku
    /// included, and then compared with the level the sessions a person started ran at.
    @Test func thePinIsTheOneForTheSessionsOwnModel() throws {
        var idx = SessionIndex()
        idx.sessions = [record("s1", model: "claude-opus-5", effort: ["high": 5_000], turns: 5_000, child: false),
                        record("k1", model: "claude-haiku-4-5-20251001", effort: ["low": 8_000], turns: 8_000, child: true)]
        idx.coverage = [.claude: SessionCoverage()]
        let claude = ClaudeConfig(home: URL(fileURLWithPath: "/fixture/.claude"), userSettingsPath: "/fixture/.claude/settings.json",
                                  userSettings: ["modelSettings": ["claude-opus-5": ["effortLevel": "high"], "claude-haiku-4-5": ["effortLevel": "low"]]])
        let switches = SwitchInventory.build(inventory: Inventory(), sessions: idx, bench: [:], forecasts: [:], claude: claude,
                                             codex: CodexConfig(home: URL(fileURLWithPath: "/fixture/.codex"), configPath: "/fixture/.codex/config.toml", text: ""),
                                             environment: [:])
        let effort = try #require(switches.first { $0.agent == .claude && $0.key == "effortLevel" })
        #expect(effort.agreement == .agrees, "\(effort.note ?? "")")
    }

    /// Plain containment called `gpt-5.1-codex` and `gpt-5.1-codex-max` the same model.
    @Test func onlyAnAliasStandsForALongerName() {
        #expect(SwitchInventory.modelAgreement(configured: "gpt-5.1-codex", effective: "gpt-5.1-codex-max") == .notComparable)
        #expect(SwitchInventory.modelAgreement(configured: "claude-sonnet-4", effective: "claude-sonnet-4-5-20250929") == .notComparable)
        #expect(SwitchInventory.modelAgreement(configured: "opus[1m]", effective: "claude-opus-5[1m]") == .agrees)
        #expect(SwitchInventory.modelAgreement(configured: "claude-haiku-4-5", effective: "claude-haiku-4-5-20251001") == .agrees)
        #expect(SwitchInventory.modelAgreement(configured: "gpt-5.5", effective: "gpt-5.5") == .agrees)
    }
}

// MARK: - The same order on every launch

struct TieOrderTests {
    @Test func equalHookTotalsAreOrderedByProject() {
        let metrics: [String: Any] = ["hook_duration_ms_count": 2, "hook_duration_ms_avg": 5.0]
        let entries: [String: [String: Any]] = ["/b": ["lastSessionMetrics": metrics], "/a": ["lastSessionMetrics": metrics], "/c": ["lastSessionMetrics": metrics]]
        #expect(AppModel.hookMetrics(projectEntries: entries).map(\.project) == ["/a", "/b", "/c"])
    }
}

// MARK: - Units at their boundary

struct FormatBoundaryTests {
    @Test func aValueThatRoundsIntoTheNextUnitIsWrittenInIt() {
        #expect(Format.millis(999.7) == "1.00 s")
        #expect(Format.millis(999.4) == "999 ms")
        #expect(Format.usd(9.996) == "$10")
        #expect(Format.usd(9.994) == "$9.99")
        #expect(Format.usd(0.00996) == "$0.01")
        #expect(Format.usd(0.0012) == "$0.0012")
    }
}

// MARK: - A skill inside a grouping folder

/// Claude Code (2.1.280) lists its skills folder and opens each entry's own `SKILL.md`, one level down and no
/// further. A skill a folder deeper was still counted as visible to Claude, charged to its 1 % listing budget, and
/// could be named among the descriptions that budget drops. Codex walks the tree, so it still reads the skill.
@Suite(.sandboxedWrites)
struct NestedSkillVisibilityTests {
    @Test func aSkillInsideAGroupingFolderIsNotInClaudesListing() throws {
        let root = TestSandbox.tempDirectory("nested-skill")
        let skills = root.appending(path: "skills")
        for dir in ["top", "group/inner"] {
            let d = skills.appending(path: dir)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try "---\nname: \(d.lastPathComponent)\ndescription: d\n---\n".write(to: d.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        }
        let claude = ClaudeConfig(home: root, userSettingsPath: root.appending(path: "settings.json").path, userSettings: [:])
        let codex = CodexConfig(home: root, configPath: root.appending(path: "config.toml").path, text: "")
        let location = SkillLocation(url: skills, scope: .user, owner: .claude, visibleTo: [.claude, .codex],
                                     projectPath: nil, pluginId: nil, disabledReason: nil)
        let found = SkillScanner.scan(location: location, claude: claude, codex: codex, lock: [:]).skills
        let byName = Dictionary(found.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        #expect(byName["top"]?.visibleTo == [.claude, .codex])
        #expect(byName["inner"]?.visibleTo == [.codex], "Claude Code reads <skills>/<name>/SKILL.md and nothing deeper")
    }
}

// MARK: - Codex's path rule, by Codex's comparison

/// Codex canonicalizes a `skills.config` path and compares it with the skill's own canonical `SKILL.md` path,
/// and nothing else (`skills_config.rs`, `is_skill_enabled`, 0.148). A rule naming the folder read as disabling
/// the skill, which Codex never does with it; and a rule written to the file behind a symlinked folder — what
/// Codex's own switch writes — was not read, so the skill showed enabled and "Enable for Codex" removed nothing.
@Suite(.sandboxedWrites)
struct CodexPathRuleTests {
    private func rule(_ text: String, skillFile: String, directory: String) -> CodexConfig.SkillRule? {
        CodexConfig(home: FS.home, configPath: "", text: text).codexSkillRule(skillFile: skillFile, directory: directory, name: "deploy")
    }

    @Test func aRuleNamingTheFolderDoesNotDisableTheSkill() {
        #expect(rule("[[skills.config]]\npath = \"/s/deploy\"\nenabled = false\n", skillFile: "/s/deploy/SKILL.md", directory: "/s/deploy") == nil)
        #expect(rule("[[skills.config]]\npath = \"/s/deploy/SKILL.md\"\nenabled = false\n", skillFile: "/s/deploy/SKILL.md", directory: "/s/deploy") != nil)
        #expect(rule("[[skills.config]]\npath = \"/s/deploy/skill.md\"\nenabled = false\n", skillFile: "/s/deploy/SKILL.md", directory: "/s/deploy") != nil)
    }

    @Test func aRuleWrittenToTheFileBehindALinkSelectsTheSkill() throws {
        let root = TestSandbox.tempDirectory("codex-rule-link")
        let real = root.appending(path: "store/deploy")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try "---\nname: deploy\ndescription: d\n---\n".write(to: real.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        let skills = root.appending(path: "skills")
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        let link = skills.appending(path: "deploy")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let linked = link.appending(path: "SKILL.md").path, resolved = real.appending(path: "SKILL.md").path

        let written = "[[skills.config]]\npath = \"\(resolved)\"\nenabled = false\n"
        #expect(rule(written, skillFile: linked, directory: link.path) != nil, "the resolved path is the skill's own file")
        let viaLink = "[[skills.config]]\npath = \"\(linked)\"\nenabled = false\n"
        #expect(rule(viaLink, skillFile: resolved, directory: real.path) != nil)

        let out = CodexConfigEditor.skillEnabledEdit(written, path: link.path, enabled: true)
        #expect(rule(out, skillFile: linked, directory: link.path) == nil, "\(out)")
        #expect(!out.contains(resolved), "the rule holding the skill was left in place:\n\(out)")
    }
}

// MARK: - A folder first needed by a later scan

/// The probe ran once per process and settled all three folders then, so a folder the launch had no reason to
/// open stayed "not needed" for good. A rescan that found a project in `~/Documents` read it unguarded and met
/// macOS's dialog mid-scan, each read waiting out its deadline, with no waiting line and no rescan once answered.
struct FolderClaimTests {
    @Test func aFolderFirstNeededByALaterScanIsAskedForThen() {
        let now = Date()
        let first = FolderAccessProbe.claim(states: [:], needed: [], now: now) { _ in true }
        #expect(first.ask.isEmpty)
        #expect(ProtectedFolder.allCases.allSatisfy { first.states[$0] == .notNeeded })

        let second = FolderAccessProbe.claim(states: first.states, needed: [.documents], now: now) { _ in true }
        #expect(second.ask == [.documents])
        #expect(second.states[.documents] == .waiting(since: now))
        #expect(second.states[.desktop] == .notNeeded)

        let third = FolderAccessProbe.claim(states: second.states, needed: [.documents], now: now) { _ in true }
        #expect(third.ask.isEmpty, "a folder already waiting is not asked for twice")
    }

    @Test func anAnsweredFolderIsNotAskedForAgain() {
        let states: [ProtectedFolder: FolderAccessState] = [.desktop: .granted(seconds: 0.1), .documents: .denied("Operation not permitted"), .downloads: .notNeeded]
        let d = FolderAccessProbe.claim(states: states, needed: Set(ProtectedFolder.allCases), now: Date()) { $0 != .downloads }
        #expect(d.ask.isEmpty)
        #expect(d.states[.desktop] == .granted(seconds: 0.1))
        #expect(d.states[.documents] == .denied("Operation not permitted"))
        #expect(d.states[.downloads] == .absent)
    }
}

// MARK: - Front matter comments and brackets

struct FrontMatterFlowTests {
    private func fm(_ block: String) -> FrontMatter { FrontMatter.parse("---\n\(block)---\nbody\n") }

    /// `- Bash   # needed for git log` came back as the tool "Bash   # needed for git log".
    @Test func aListItemsCommentIsNotPartOfIt() {
        #expect(fm("name: reviewer\ntools:\n  - Read\n  - Bash   # needed for git log\n").stringList("tools") == ["Read", "Bash"])
    }

    /// The form Claude Code's docs show for `argument-hint`, and a tag in a description, are strings — which is how
    /// Claude Code reads them once YAML refuses the line. They came back as a list.
    @Test func bracketsThatDoNotEndTheValueAreText() {
        let f = fm("name: triage\nargument-hint: [pr-number] [priority]\ndescription: [beta] Triage issues\n")
        #expect(f["argument-hint"] == .string("[pr-number] [priority]"))
        #expect(f.string("description") == "[beta] Triage issues")
    }

    /// A bracket that never closed swallowed every key below it, so a sub-agent Claude Code loads read as nameless.
    @Test func anUnclosedBracketDoesNotSwallowTheKeysBelowIt() {
        let f = fm("tools: [Read, Grep\nname: reviewer\ndescription: Reviews code\n")
        #expect(f.string("name") == "reviewer")
        #expect(f.string("description") == "Reviews code")
    }

    @Test func flowCollectionsStillParse() {
        let f = fm("tools: [Read, Grep]  # the two it needs\nmore: [\n  a,\n  b\n]\nenv: {A: 1,\n  B: 2}\nname: x\n")
        #expect(f.stringList("tools") == ["Read", "Grep"])
        #expect(f.stringList("more") == ["a", "b"])
        #expect(f["env"]?.mapValue?.keys.sorted() == ["A", "B"])
        #expect(f.string("name") == "x")
    }
}

// MARK: - TOML Codex refuses

/// Anything unquoted with a dash or a colon passed for a date, and a key given twice kept its last value without
/// complaint, so `sandbox_mode = read-only` or a repeated `model` parsed cleanly here while Codex refused the file.
struct TOMLStrictnessTests {
    @Test func anUnquotedStringIsAnErrorButIsStillRead() {
        let doc = TOMLParser.parse("model = \"gpt-5\"\nsandbox_mode = read-only\n")
        #expect(doc.error?.contains("must be quoted") == true, "\(doc.error ?? "no error")")
        #expect(doc["sandbox_mode"]?.string == "read-only")
        #expect(doc["model"]?.string == "gpt-5")
        #expect(throws: FixExecutor.FixError.self) { try CodexConfigEditor.validate("sandbox_mode = read-only\n") }
    }

    @Test func aKeyGivenTwiceIsAnError() {
        let doc = TOMLParser.parse("model = \"a\"\nmodel = \"b\"\n")
        #expect(doc.error?.contains("duplicate key 'model'") == true, "\(doc.error ?? "no error")")
        #expect(doc["model"]?.string == "b")
        // Each element of an array of tables holds its own keys.
        #expect(TOMLParser.parse("[[skills.config]]\npath = \"/a/SKILL.md\"\n\n[[skills.config]]\npath = \"/b/SKILL.md\"\n").error == nil)
    }

    @Test func datesAndTimesStillParse() {
        for v in ["1979-05-27T07:32:00Z", "1979-05-27 07:32:00-08:00", "1979-05-27T07:32:00.999", "1979-05-27", "07:32:00"] {
            let doc = TOMLParser.parse("d = \(v)\n")
            #expect(doc.error == nil, "\(v): \(doc.error ?? "")")
            #expect(doc["d"] == .datetime(v))
        }
        #expect(TOMLParser.parse("x = 1e-5\n")["x"] == .double(1e-5))
    }
}

// MARK: - What "bypassed by default" means

/// `skipDangerousModePermissionPrompt` records that Claude Code's bypass-mode warning was accepted once; it is not a
/// mode. The card read it as "Permission prompts are bypassed by default" for anyone who had ever accepted that
/// warning, while their sessions went on asking. `permissions.defaultMode` is what bypasses them.
struct PermissionPostureTests {
    private func claude(_ settings: [String: Any], local: [String: Any] = [:]) -> ClaudeConfig {
        let home = URL(fileURLWithPath: "/nonexistent/herdway-posture")
        return ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path, userSettings: settings, localSettings: local)
    }

    @Test func anAcceptedWarningIsNotABypassedDefault() {
        let f = DoctorEngine.claudePermissionPosture(claude(["skipDangerousModePermissionPrompt": true]))
        #expect(f?.id == "safety.claude.bypass-warning")
        #expect(f?.title.contains("by default") == false)
    }

    @Test func theDefaultModeIsWhatBypassesPrompts() {
        let f = DoctorEngine.claudePermissionPosture(claude(["permissions": ["defaultMode": "bypassPermissions"], "skipDangerousModePermissionPrompt": true]))
        #expect(f?.id == "safety.claude.bypass")
        #expect(f?.title == "Permission prompts are bypassed by default")
        #expect(DoctorEngine.claudePermissionPosture(claude(["permissions": ["defaultMode": "acceptEdits"]])) == nil)
        // The nearer file decides, as Claude Code merges `permissions` key by key.
        #expect(DoctorEngine.claudePermissionPosture(claude(["permissions": ["defaultMode": "bypassPermissions"]],
                                                            local: ["permissions": ["defaultMode": "default"]])) == nil)
    }
}

// MARK: - One instruction file where the agent reads one

/// Codex reads one file per directory — the first of `AGENTS.override.md` and `AGENTS.md` that exists — and in its
/// home the override when it has any text (codex-rs 0.148). OpenCode reads the first of `AGENTS.md` and `CLAUDE.md`
/// it finds and no other name, and never `.claude/CLAUDE.md` (1.14.29). Where a project held two, both were listed
/// as loaded and both charged to the forecast.
@Suite(.sandboxedWrites)
struct InstructionPrecedenceTests {
    private func record(_ path: String, _ kind: InstructionKind, project: String?, loadedBy: Set<AgentKind>, tokens: Int = 100,
                        warnings: [String] = []) -> InstructionFileRecord {
        InstructionFileRecord(kind: kind, path: path, projectPath: project, loadedBy: loadedBy, loadPolicy: .always, lines: 1, bytes: tokens * 4,
                              tokensEstimate: tokens, imports: [], missingImports: [], description: nil, modified: nil, warnings: warnings)
    }

    private func instructions(_ agent: AgentKind, project: URL, inv: Inventory = Inventory()) -> [String] {
        var cache = ContextForecaster.FileTokenCache()
        let dir = project.deletingLastPathComponent()
        return ContextForecaster.projectItems(
            agent: agent, project: project.path, inv: inv, bench: [:],
            claude: ClaudeConfig(home: dir, userSettingsPath: dir.appending(path: "settings.json").path, userSettings: [:]),
            codex: CodexConfig(home: dir, configPath: dir.appending(path: "config.toml").path, text: ""),
            claudeWindow: 200_000, codexWindow: 272_000, cache: &cache
        ).items.filter { $0.category == .instructions }.compactMap(\.path)
    }

    @Test func codexReadsTheOverrideInPlaceOfAgentsMd() throws {
        let project = TestSandbox.tempDirectory("codex-override").appending(path: "p")
        try FileManager.default.createDirectory(at: project.appending(path: ".git"), withIntermediateDirectories: true)
        try "Use the override.\n".write(to: project.appending(path: "AGENTS.override.md"), atomically: true, encoding: .utf8)
        try String(repeating: "Shared rules. ", count: 200).write(to: project.appending(path: "AGENTS.md"), atomically: true, encoding: .utf8)
        #expect(instructions(.codex, project: project) == [project.appending(path: "AGENTS.override.md").path])
        #expect(InstructionScanner.projectInstructionReaders("AGENTS.md", present: ["AGENTS.md", "AGENTS.override.md"], installed: [.codex, .cursor]) == [.cursor])
        #expect(InstructionScanner.projectInstructionReaders("AGENTS.md", present: ["AGENTS.md"], installed: [.codex, .cursor]) == [.codex, .cursor])
    }

    @Test func codexsGlobalOverrideReplacesItsAgentsMdWhenItHasText() throws {
        let home = TestSandbox.tempDirectory("codex-home")
        #expect(CodexConfig.globalInstructionsFile(in: home) == nil)
        try "Global rules.\n".write(to: home.appending(path: "AGENTS.md"), atomically: true, encoding: .utf8)
        #expect(CodexConfig.globalInstructionsFile(in: home)?.lastPathComponent == "AGENTS.md")
        try "  \n\n".write(to: home.appending(path: "AGENTS.override.md"), atomically: true, encoding: .utf8)
        #expect(CodexConfig.globalInstructionsFile(in: home)?.lastPathComponent == "AGENTS.md", "a blank override falls through")
        try "Override.\n".write(to: home.appending(path: "AGENTS.override.md"), atomically: true, encoding: .utf8)
        #expect(CodexConfig.globalInstructionsFile(in: home)?.lastPathComponent == "AGENTS.override.md")

        // The forecast charges the one Codex loads.
        let project = TestSandbox.tempDirectory("codex-home-project").appending(path: "p")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        var inv = Inventory()
        inv.instructionFiles = [record(home.appending(path: "AGENTS.override.md").path, .agentsOverride, project: nil, loadedBy: [.codex]),
                                record(home.appending(path: "AGENTS.md").path, .agentsMd, project: nil, loadedBy: [])]
        #expect(instructions(.codex, project: project, inv: inv) == [home.appending(path: "AGENTS.override.md").path])
    }

    @Test func aRepositoryInsideARepositoryStopsAtItsOwnRoot() throws {
        let outer = TestSandbox.tempDirectory("nested-repo")
        let project = outer.appending(path: "vendor/lib")
        try FileManager.default.createDirectory(at: outer.appending(path: ".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project.appending(path: ".git"), withIntermediateDirectories: true)
        try "Outer rules.\n".write(to: outer.appending(path: "AGENTS.md"), atomically: true, encoding: .utf8)
        #expect(ContextForecaster.gitAncestors(of: project.path).isEmpty)
        #expect(instructions(.codex, project: project).isEmpty, "the outer repository's AGENTS.md was charged to the inner one")
        // A plain folder inside a repository still reads up to the repository's root.
        let sub = outer.appending(path: "src")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        #expect(ContextForecaster.gitAncestors(of: sub.path).first == outer.path)
        #expect(instructions(.codex, project: sub) == [outer.appending(path: "AGENTS.md").path])
    }

    @Test func openCodeReadsAgentsMdInPlaceOfClaudeMd() {
        #expect(InstructionScanner.projectInstructionReaders("CLAUDE.md", present: ["AGENTS.md"], installed: [.claude, .opencode]) == [.claude])
        #expect(InstructionScanner.projectInstructionReaders("CLAUDE.md", present: [], installed: [.claude, .opencode]) == [.claude, .opencode])
        #expect(InstructionScanner.projectInstructionReaders(".claude/CLAUDE.md", present: [], installed: [.claude, .opencode]) == [.claude])

        let project = URL(fileURLWithPath: "/fixture/opencode-project")
        var inv = Inventory()
        inv.instructionFiles = [record(project.path + "/AGENTS.md", .agentsMd, project: project.path, loadedBy: [.opencode]),
                                record(project.path + "/CLAUDE.md", .claudeMd, project: project.path, loadedBy: [.claude])]
        #expect(instructions(.opencode, project: project, inv: inv) == [project.path + "/AGENTS.md"])
    }

    /// A file no agent loads costs no session anything, and the card says it costs every one.
    @Test func aShadowedFileIsNotReportedAsOversized() async {
        var inv = Inventory()
        inv.instructionFiles = [record("/fixture/shadowed/AGENTS.md", .agentsMd, project: "/fixture/shadowed", loadedBy: [], tokens: 9_000,
                                       warnings: ["Over 200 lines."]),
                                record("/fixture/loaded/AGENTS.md", .agentsMd, project: "/fixture/loaded", loadedBy: [.codex], tokens: 9_000,
                                       warnings: ["Over 200 lines."])]
        let ids = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport(),
                                                environment: [:], autoBench: false).map(\.id)
        #expect(ids.contains("context.instr./fixture/loaded/AGENTS.md"))
        #expect(!ids.contains("context.instr./fixture/shadowed/AGENTS.md"))
    }
}

// MARK: - A key given twice

/// `JSON.parse`, which Claude Code reads its settings with, keeps a repeated key's last value; `JSONSerialization`
/// keeps its first. Herdway showed the value Claude Code ignores, a splice changed the copy it ignores, and a full
/// render wrote the first value back as the only one — changing a setting nobody asked to change.
@Suite(.sandboxedWrites)
struct DuplicateJSONKeyTests {
    @Test func theRepeatedKeyIsFoundAtAnyDepth() {
        #expect(JSONC.duplicateKey(in: #"{"model": "a", "x": 1, "model": "b"}"#) == "model")
        #expect(JSONC.duplicateKey(in: #"{"permissions": {"allow": [], "deny": [], "allow": ["Bash"]}}"#) == "permissions.allow")
        #expect(JSONC.duplicateKey(in: #"{"a": "a", "a": 1}"#) == "a")
        // Values and array elements are not keys, and one key in two objects is no repeat.
        #expect(JSONC.duplicateKey(in: #"{"model": "model", "list": ["model", "model"], "a": {"k": 1}, "b": {"k": 2}}"#) == nil)
        #expect(JSONC.duplicateKey(in: #"{"hooks": {"PreToolUse": [{"matcher": "a"}, {"matcher": "b"}]}}"#) == nil)
        #expect(JSONC.duplicateKey(in: #"{"s": "a \"quoted\" {brace", "t": 1}"#) == nil)
    }

    @Test func anEditToAFileWithARepeatedKeyIsRefused() throws {
        let file = TestSandbox.tempDirectory("dup-key").appending(path: "settings.json")
        try "{\n  \"model\": \"opus\",\n  \"effortLevel\": \"high\",\n  \"model\": \"sonnet\"\n}\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: FixExecutor.FixError.self) { try ClaudeSettingsEditor.planSet(file: file.path, key: "effortLevel", jsonValue: "\"xhigh\"") }
        try "{\n  \"model\": \"opus\",\n  \"effortLevel\": \"high\"\n}\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: Never.self) { try ClaudeSettingsEditor.planSet(file: file.path, key: "effortLevel", jsonValue: "\"xhigh\"") }
    }
}
