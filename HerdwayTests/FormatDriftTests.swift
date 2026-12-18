import Testing
import Foundation
import SQLite3
@testable import Herdway

// Format drift in two agents Herdway reads from someone else's writer: OpenCode and GitHub Copilot CLI. Verified
// 2026-10-02 against opencode v1.18.34 and Copilot CLI 1.0.91; the evidence for each rule is beside the rule, in
// `AgentStoreFormats.swift` and `SessionIndexer.swift`. Antigravity's are in `AntigravityTests.swift`.
//
// Every fixture below is written the way the vendor's writer writes it — the same field names, nesting and key
// order — and names the writer it copies. Every agent root points into the sandbox; nothing reads this Mac's stores.

// MARK: - Fixtures

nonisolated(unsafe) private let isoFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()
private func iso(_ d: Date) -> String { isoFormatter.string(from: d) }

private func write(_ lines: [String], to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
}

private func makeDatabase(_ url: URL, _ sql: String) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var db: OpaquePointer?
    try #require(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
    defer { sqlite3_close(db) }
    var error: UnsafeMutablePointer<CChar>?
    let rc = sqlite3_exec(db, sql, nil, nil, &error)
    let message = error.map { String(cString: $0) } ?? ""
    sqlite3_free(error)
    try #require(rc == SQLITE_OK, "\(message)")
}

// MARK: - OpenCode

/// The `session` table as OpenCode's own migrations leave it — the `.schema` of a v1.14.29 database on this Mac,
/// which matches packages/core/src/session/sql.ts at v1.18.34 column for column.
private let openCodeSessionDDL = """
    CREATE TABLE `session` (`id` text PRIMARY KEY, `project_id` text NOT NULL, `parent_id` text, `slug` text NOT NULL, `directory` text NOT NULL,
      `title` text NOT NULL, `version` text NOT NULL, `share_url` text, `summary_additions` integer, `summary_deletions` integer, `summary_files` integer,
      `summary_diffs` text, `revert` text, `permission` text, `time_created` integer NOT NULL, `time_updated` integer NOT NULL, `time_compacting` integer,
      `time_archived` integer, `workspace_id` text, `path` text, `agent` text, `model` text, `cost` real DEFAULT 0 NOT NULL,
      `tokens_input` integer DEFAULT 0 NOT NULL, `tokens_output` integer DEFAULT 0 NOT NULL, `tokens_reasoning` integer DEFAULT 0 NOT NULL,
      `tokens_cache_read` integer DEFAULT 0 NOT NULL, `tokens_cache_write` integer DEFAULT 0 NOT NULL, `metadata` text);
    """

@Suite(.sandboxedWrites)
struct OpenCodeSessionRowTests {
    private func row(_ id: String, version: String, model: String?, output: Int, reasoning: Int, now: Int) -> String {
        let modelValue = model.map { "'\($0)'" } ?? "NULL"
        return """
            INSERT INTO session (id, project_id, slug, directory, title, version, time_created, time_updated, agent, model, cost,
                                 tokens_input, tokens_output, tokens_reasoning, tokens_cache_read, tokens_cache_write)
            VALUES ('\(id)', 'prj', 'brave-otter', '/work/app', 'Fix the parser', '\(version)', \(now - 60_000), \(now), 'build', \(modelValue), 0.0034,
                    245, \(output), \(reasoning), 14336, 0);
            """
    }

    /// On this Mac's own database HEAD read a session as "41 output (47 thinking)": the thinking larger than the output
    /// that is meant to hold it, and missing from every total.
    @Test func reasoningIsAddedToOutputOnceAndTheModelIsReadFromItsObject() throws {
        let db = TestSandbox.tempDirectory("opencode-current").appending(path: "opencode.db")
        let now = Int(Date().timeIntervalSince1970 * 1_000)
        // drizzle `text({ mode: "json" })` stores `JSON.stringify({ id, providerID })`; `variant` is dropped when unset.
        try makeDatabase(db, openCodeSessionDDL
            + row("ses_current", version: "1.18.34", model: #"{"id":"claude-sonnet-4-5","providerID":"anthropic"}"#, output: 41, reasoning: 47, now: now)
            + row("ses_variant", version: "1.14.40", model: #"{"id":"gpt-5.2","providerID":"openai","variant":"high"}"#, output: 10, reasoning: 0, now: now)
            + row("ses_nomodel", version: "1.14.29", model: nil, output: 10, reasoning: 0, now: now))
        let rows = OpenCodeSessionsReader.sessions(db: db, cutoff: Date().addingTimeInterval(-3_600)).rows
        let current = try #require(rows.first { $0.sessionId == "ses_current" })
        #expect(current.usage == TokenUsage(input: 245, output: 88, cacheRead: 14_336, cacheWrite5m: 0, cacheWrite1h: 0, reasoning: 47))
        #expect(current.usage.total == 245 + 14_336 + 41 + 47)
        #expect(current.effectiveUsageAvailability.isComplete)
        #expect(current.models == ["claude-sonnet-4-5"])
        #expect(current.cliVersion == "1.18.34")
        #expect(current.costEstimate == 0.0034, "OpenCode's own cost is kept as it recorded it")
        #expect(try #require(rows.first { $0.sessionId == "ses_variant" }).models == ["gpt-5.2"])
        #expect(try #require(rows.first { $0.sessionId == "ses_nomodel" }).models.isEmpty, "a session from before v1.14.34 names no model")
    }

    /// A session first written before v1.3.16 holds output that may already include its reasoning (backfilled from
    /// messages of either kind), so its reasoning is not added and its total says it is partial.
    @Test func aSessionFromBeforeTheSubtractionIsPartialRatherThanCountedTwice() throws {
        let db = TestSandbox.tempDirectory("opencode-old").appending(path: "opencode.db")
        let now = Int(Date().timeIntervalSince1970 * 1_000)
        try makeDatabase(db, openCodeSessionDDL
            + row("ses_old", version: "1.3.15", model: nil, output: 41, reasoning: 47, now: now)
            + row("ses_old_plain", version: "1.2.27", model: nil, output: 41, reasoning: 0, now: now))
        let rows = OpenCodeSessionsReader.sessions(db: db, cutoff: Date().addingTimeInterval(-3_600)).rows
        let old = try #require(rows.first { $0.sessionId == "ses_old" })
        #expect(old.usage.output == 41)
        #expect(old.usage.reasoning == 0)
        #expect(old.effectiveUsageAvailability.isPartial)
        #expect(!old.effectiveUsageAvailability.has(.reasoning))
        #expect(old.usageTotalText.contains("partial"))
        let plain = try #require(rows.first { $0.sessionId == "ses_old_plain" })
        #expect(plain.effectiveUsageAvailability.isComplete, "with no reasoning there is nothing to count twice")
        #expect(plain.usage.output == 41)
    }

    @Test func theRulesOnTheirOwn() {
        #expect(OpenCodeSessionRow.modelName(#"{"id":"claude-opus-4-7","providerID":"anthropic"}"#) == "claude-opus-4-7")
        #expect(OpenCodeSessionRow.modelName(#"{"providerID":"x","modelID":"m-1"}"#) == "m-1")
        #expect(OpenCodeSessionRow.modelName("gpt-5.5") == "gpt-5.5", "a plain name stands as it is")
        #expect(OpenCodeSessionRow.modelName(#"{"providerID":"x"}"#) == nil)
        #expect(OpenCodeSessionRow.modelName("{not json") == nil)
        #expect(OpenCodeSessionRow.modelName("") == nil)
        #expect(OpenCodeSessionRow.modelName(nil) == nil)
        #expect(OpenCodeSessionRow.outputExcludesReasoning(version: "1.3.16") == true)
        #expect(OpenCodeSessionRow.outputExcludesReasoning(version: "1.14.29") == true)
        #expect(OpenCodeSessionRow.outputExcludesReasoning(version: "1.3.15") == false)
        #expect(OpenCodeSessionRow.outputExcludesReasoning(version: "0.15.8") == false)
        #expect(OpenCodeSessionRow.outputExcludesReasoning(version: "local") == nil)
        #expect(OpenCodeSessionRow.outputExcludesReasoning(version: "0.0.0-dev-202609301200") == nil)
        #expect(OpenCodeSessionRow.outputExcludesReasoning(version: nil) == nil)
    }
}

// MARK: - GitHub Copilot CLI

/// `session-store.db` as Copilot CLI 1.0.54 created it on this Mac (`.schema`), and the per-call usage table 1.0.69+
/// adds to it (DDL as it stands in 1.0.91's runtime.node, `CREATE TABLE IF NOT EXISTS assistant_usage_events`).
private enum CopilotStore {
    static let sessionsDDL = """
        CREATE TABLE sessions (id TEXT PRIMARY KEY, cwd TEXT, repository TEXT, host_type TEXT, branch TEXT, summary TEXT,
          created_at TEXT DEFAULT (datetime('now')), updated_at TEXT DEFAULT (datetime('now')));
        CREATE TABLE turns (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL REFERENCES sessions(id), turn_index INTEGER NOT NULL,
          user_message TEXT, assistant_response TEXT, timestamp TEXT DEFAULT (datetime('now')), UNIQUE(session_id, turn_index));
        """
    static let usageDDL = """
        CREATE TABLE IF NOT EXISTS assistant_usage_events (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL REFERENCES sessions(id),
          turn_index INTEGER, agent_id TEXT, parent_tool_call_id TEXT, model TEXT NOT NULL, copilot_usage_model TEXT, input_tokens INTEGER,
          output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER, reasoning_tokens INTEGER, total_nano_aiu INTEGER,
          request_multiplier REAL, duration_ms INTEGER, time_to_first_token_ms INTEGER, output_ttft_ms REAL, inter_token_latency_ms INTEGER,
          initiator TEXT, api_endpoint TEXT, reasoning_effort TEXT, finish_reason TEXT, content_filter_triggered INTEGER, token_details_json TEXT,
          created_at TEXT DEFAULT (datetime('now')));
        """
    static func session(_ id: String, at t: String, turns: Int) -> String {
        var sql = "INSERT INTO sessions (id, cwd, repository, host_type, branch, summary, created_at, updated_at) VALUES ('\(id)', '/work/app', 'acme/app', 'github', 'main', 'Fix the build', '\(t)', '\(t)');"
        for i in 0..<turns { sql += "INSERT INTO turns (session_id, turn_index, user_message, assistant_response, timestamp) VALUES ('\(id)', \(i), 'q', 'a', '\(t)');" }
        return sql
    }
    static func usage(_ id: String, model: String, input: Int, output: Int, cacheRead: Int, cacheWrite: Int, reasoning: Int? = 0, at t: String) -> String {
        "INSERT INTO assistant_usage_events (session_id, turn_index, model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens, total_nano_aiu, request_multiplier, duration_ms, initiator, created_at) VALUES ('\(id)', 0, '\(model)', \(input), \(output), \(cacheRead), \(cacheWrite), \(reasoning.map(String.init) ?? "NULL"), 1000, 1.0, 1200, NULL, '\(t)');"
    }
}

/// `session-state/<id>/events.jsonl` lines as Copilot CLI writes them: `{type, data, id, timestamp, parentId}`, with
/// `data` as the published schema (schemas/session-events.schema.json, 1.0.39 and 1.0.91) and this Mac's 1.0.54 logs
/// have it. `session.shutdown`'s `modelMetrics.<model>.usage` holds the whole prompt in `inputTokens`, cache reads
/// and writes included, and the whole completion in `outputTokens`.
private struct CopilotLog {
    var lines: [String] = []
    var clock = Date().addingTimeInterval(-7_200)
    var n = 0

    private mutating func event(_ type: String, _ data: String) {
        n += 1
        clock = clock.addingTimeInterval(30)
        let parent = n == 1 ? "null" : "\"e\(n - 1)\""
        lines.append(#"{"type":"\#(type)","data":\#(data),"id":"e\#(n)","timestamp":"\#(iso(clock))","parentId":\#(parent)}"#)
    }
    var now: Date { clock }

    mutating func start(_ session: String, version: String) {
        event("session.start", #"{"sessionId":"\#(session)","version":1,"producer":"copilot-agent","copilotVersion":"\#(version)","startTime":"\#(iso(clock))","context":{"cwd":"/work/app"},"alreadyInUse":false,"remoteSteerable":false}"#)
    }
    mutating func resume() {
        event("session.resume", #"{"resumeTime":"\#(iso(clock))","eventCount":\#(n),"selectedModel":"claude-sonnet-4.6","context":{"cwd":"/work/app"},"alreadyInUse":false,"remoteSteerable":false}"#)
    }
    mutating func prompt(_ text: String) {
        event("user.message", #"{"content":"\#(text)","transformedContent":"\#(text)","attachments":[],"interactionId":"i\#(n)"}"#)
    }
    /// One model call: `assistant.message` carries its `completion_tokens` as `outputTokens`.
    mutating func reply(model: String, output: Int) {
        event("assistant.turn_start", #"{"turnId":"\#(n)","interactionId":"i1"}"#)
        event("assistant.message", #"{"messageId":"m\#(n)","model":"\#(model)","content":"Done.","toolRequests":[],"interactionId":"i1","turnId":"\#(n)","outputTokens":\#(output),"requestId":"r\#(n)"}"#)
        event("assistant.turn_end", #"{"turnId":"\#(n)"}"#)
    }
    struct Metric { var model: String; var requests: Int; var input: Int; var output: Int; var cacheRead: Int; var cacheWrite: Int; var reasoning = 0 }
    mutating func shutdown(_ metrics: [Metric]) {
        let models = metrics.map {
            #""\#($0.model)":{"requests":{"count":\#($0.requests),"cost":1},"usage":{"inputTokens":\#($0.input),"outputTokens":\#($0.output),"cacheReadTokens":\#($0.cacheRead),"cacheWriteTokens":\#($0.cacheWrite),"reasoningTokens":\#($0.reasoning)}}"#
        }.joined(separator: ",")
        event("session.shutdown", #"{"shutdownType":"routine","totalPremiumRequests":1,"totalApiDurationMs":4200,"sessionStartTime":\#(Int(clock.timeIntervalSince1970 * 1_000)),"codeChanges":{"linesAdded":0,"linesRemoved":0,"filesModified":[]},"modelMetrics":{\#(models)},"currentModel":"claude-sonnet-4.6","currentTokens":20000,"systemTokens":9000,"conversationTokens":11000,"toolDefinitionsTokens":5000}"#)
    }

    /// `<COPILOT_HOME>/session-state/<id>/events.jsonl`.
    func save(_ session: String, in home: URL) throws {
        try write(lines, to: home.appending(path: "session-state/\(session)/events.jsonl"))
    }
}

@Suite(.sandboxedWrites)
struct CopilotUsageTests {
    private func store(_ purpose: String, _ sql: String) throws -> URL {
        let home = TestSandbox.tempDirectory(purpose)
        try makeDatabase(home.appending(path: "session-store.db"), sql)
        return home
    }
    private func read(_ home: URL) -> [SessionRecord] {
        CopilotSessions.sessions(db: home.appending(path: "session-store.db"), cutoff: Date().addingTimeInterval(-86_400)).inWindow
    }

    /// HEAD said "not recorded" for every Copilot session; on this Mac 11 of 12 logs hold a shutdown summary.
    @Test func aShutdownSummaryIsTheSessionsUsage() throws {
        let id = "11111111-2222-4333-8444-555555555555"
        var log = CopilotLog()
        log.start(id, version: "1.0.54")
        log.prompt("Fix the build")
        log.reply(model: "claude-sonnet-4.6", output: 180)
        log.reply(model: "claude-sonnet-4.6", output: 120)
        log.shutdown([.init(model: "claude-sonnet-4.6", requests: 2, input: 40_000, output: 300, cacheRead: 30_000, cacheWrite: 9_000)])
        let home = try store("copilot-shutdown", CopilotStore.sessionsDDL + CopilotStore.session(id, at: iso(log.now), turns: 1))
        try log.save(id, in: home)

        let r = try #require(read(home).first)
        // `inputTokens` is the whole prompt: what is left after the cache reads and writes is the uncached part.
        #expect(r.usage == TokenUsage(input: 1_000, output: 300, cacheRead: 30_000, cacheWrite5m: 9_000, cacheWrite1h: 0, reasoning: 0))
        #expect(r.usage.total == 40_300)
        #expect(r.effectiveUsageAvailability.isComplete)
        #expect(r.models == ["claude-sonnet-4.6"])
        #expect(r.cliVersion == "1.0.54")
        // Copilot spells Anthropic's model with a dot; it is the same model, priced at the same API rate as any agent's
        // (`Pricing.price(for:)` reads `claude-` ids' dots as dashes). The estimate is the API rate, never Copilot's bill.
        let expected = try #require(Pricing.cost(model: "claude-sonnet-4-6", input: 1_000, output: 300, cacheRead: 30_000,
                                                 cacheWrite5m: 9_000, cacheWrite1h: 0))
        #expect(abs((r.costEstimate ?? -1) - expected) < 1e-9, "\(String(describing: r.costEstimate)) vs \(expected)")
    }

    /// A model the price table knows is priced like any other agent's.
    @Test func aKnownModelIsPricedAtItsOwnRates() throws {
        let id = "21111111-2222-4333-8444-555555555555"
        var log = CopilotLog()
        log.start(id, version: "1.0.54")
        log.reply(model: "gemini-2.5-pro", output: 500)
        log.shutdown([.init(model: "gemini-2.5-pro", requests: 1, input: 10_000, output: 500, cacheRead: 4_000, cacheWrite: 0)])
        let home = try store("copilot-priced", CopilotStore.sessionsDDL + CopilotStore.session(id, at: iso(log.now), turns: 1))
        try log.save(id, in: home)
        let r = try #require(read(home).first)
        let expected = try #require(Pricing.cost(model: "gemini-2.5-pro", input: 6_000, output: 500, cacheRead: 4_000, cacheWrite5m: 0, cacheWrite1h: 0))
        #expect(r.costEstimate == expected)
    }

    /// A run still open, or killed, wrote no shutdown event: its messages' `outputTokens` are all that is recorded,
    /// so the session says partial rather than giving its output as the whole.
    @Test func aRunWithoutASummaryIsPartial() throws {
        let id = "31111111-2222-4333-8444-555555555555"
        var log = CopilotLog()
        log.start(id, version: "1.0.54")
        log.prompt("Keep going")
        log.reply(model: "claude-sonnet-4.6", output: 80)
        log.reply(model: "claude-sonnet-4.6", output: 40)
        log.reply(model: "gpt-5.2", output: 25)
        let home = try store("copilot-open", CopilotStore.sessionsDDL + CopilotStore.session(id, at: iso(log.now), turns: 1))
        try log.save(id, in: home)
        let r = try #require(read(home).first)
        #expect(r.usage.output == 145)
        #expect(r.usage.input == 0)
        #expect(r.effectiveUsageAvailability.has(.output))
        #expect(!r.effectiveUsageAvailability.has(.input))
        #expect(r.usageTotalText.contains("partial"))
        #expect(r.models == ["claude-sonnet-4.6", "gpt-5.2"], "each message's output stays with the model that produced it")
    }

    /// Up to 1.0.65 each shutdown holds its own run; from 1.0.66 a resumed run starts from the last shutdown's
    /// totals (`processShutdown`), so its shutdown holds every earlier run too. Neither may count a run twice, and a
    /// crashed run between them is lost to both, which the session says.
    @Test func aResumedSessionCountsEachRunOnceWhicheverBuildWroteIt() throws {
        let id = "41111111-2222-4333-8444-555555555555"
        func session(cumulative: Bool, crashedRunBetween: Bool) throws -> SessionRecord {
            var log = CopilotLog()
            log.start(id, version: cumulative ? "1.0.66" : "1.0.54")
            log.reply(model: "claude-sonnet-4.6", output: 100)
            log.shutdown([.init(model: "claude-sonnet-4.6", requests: 1, input: 1_000, output: 100, cacheRead: 600, cacheWrite: 300)])
            if crashedRunBetween {
                log.resume()
                log.reply(model: "claude-sonnet-4.6", output: 30)
            }
            log.resume()
            log.reply(model: "claude-sonnet-4.6", output: 50)
            log.shutdown(cumulative
                ? [.init(model: "claude-sonnet-4.6", requests: 2, input: 1_600, output: 150, cacheRead: 900, cacheWrite: 500)]
                : [.init(model: "claude-sonnet-4.6", requests: 1, input: 600, output: 50, cacheRead: 300, cacheWrite: 200)])
            let home = try store("copilot-resume-\(cumulative)-\(crashedRunBetween)", CopilotStore.sessionsDDL + CopilotStore.session(id, at: iso(log.now), turns: 2))
            try log.save(id, in: home)
            return try #require(read(home).first)
        }
        let perRun = try session(cumulative: false, crashedRunBetween: false)
        let cumulative = try session(cumulative: true, crashedRunBetween: false)
        #expect(perRun.usage == TokenUsage(input: 100 + 100, output: 150, cacheRead: 900, cacheWrite5m: 500, cacheWrite1h: 0, reasoning: 0))
        #expect(cumulative.usage == perRun.usage)
        #expect(perRun.effectiveUsageAvailability.isComplete && cumulative.effectiveUsageAvailability.isComplete)

        let perRunCrash = try session(cumulative: false, crashedRunBetween: true)
        let cumulativeCrash = try session(cumulative: true, crashedRunBetween: true)
        #expect(perRunCrash.usage.output == 180, "the crashed run's messages still say what it produced")
        #expect(cumulativeCrash.usage == perRunCrash.usage)
        #expect(perRunCrash.effectiveUsageAvailability.isPartial && cumulativeCrash.effectiveUsageAvailability.isPartial)
    }

    /// From 1.0.69 every call is a row in the store, an open run's included; rows are preferred, and the runs a
    /// session finished before its first row come from its log. A row whose caches exceed its input can only have
    /// left them out of it, and is read that way.
    @Test func usageRowsCoverEveryCallAndJoinTheRunsBeforeThem() throws {
        let id = "51111111-2222-4333-8444-555555555555"
        var log = CopilotLog()
        log.start(id, version: "1.0.60")
        log.reply(model: "claude-sonnet-4.6", output: 100)
        log.shutdown([.init(model: "claude-sonnet-4.6", requests: 1, input: 1_000, output: 100, cacheRead: 600, cacheWrite: 300)])
        log.resume()
        let firstRow = log.now.addingTimeInterval(10)
        log.reply(model: "claude-sonnet-4.6", output: 70)
        log.reply(model: "gpt-5.2", output: 30)
        // Still open: no shutdown for this run.
        let sql = CopilotStore.sessionsDDL + CopilotStore.usageDDL + CopilotStore.session(id, at: iso(log.now), turns: 2)
            + CopilotStore.usage(id, model: "claude-sonnet-4.6", input: 2_000, output: 70, cacheRead: 1_500, cacheWrite: 400, at: iso(firstRow))
            + CopilotStore.usage(id, model: "gpt-5.2", input: 100, output: 30, cacheRead: 250, cacheWrite: 0, reasoning: 12, at: iso(firstRow.addingTimeInterval(20)))
        let home = try store("copilot-rows", sql)
        try log.save(id, in: home)
        let r = try #require(read(home).first)
        // Earlier run from its shutdown: 100 uncached, 100 out, 600 + 300 cache. Rows: 100 uncached (2,000 − 1,500 −
        // 400), 70 out; and 100 input taken as already uncached beside 250 cache reads, 30 out with 12 thinking.
        #expect(r.usage == TokenUsage(input: 100 + 100 + 100, output: 100 + 70 + 30, cacheRead: 600 + 1_500 + 250, cacheWrite5m: 300 + 400, cacheWrite1h: 0, reasoning: 12))
        #expect(r.effectiveUsageAvailability.isComplete, "an open run is covered by its rows")
        #expect(r.models == ["claude-sonnet-4.6", "gpt-5.2"])
    }

    /// The coverage note said "Token usage is not recorded by Copilot CLI" whatever the store held. It now names
    /// only prompted sessions with no record, and says nothing when every one has one.
    @Test func theCoverageNoteNamesOnlyWhatIsUnrecorded() async throws {
        let home = TestSandbox.tempDirectory("copilot-index")
        let copilot = home.appending(path: "copilot")
        let recorded = "61111111-2222-4333-8444-555555555555", silent = "71111111-2222-4333-8444-555555555555", idle = "81111111-2222-4333-8444-555555555555"
        var log = CopilotLog()
        log.start(recorded, version: "1.0.54")
        log.reply(model: "claude-sonnet-4.6", output: 10)
        log.shutdown([.init(model: "claude-sonnet-4.6", requests: 1, input: 100, output: 10, cacheRead: 0, cacheWrite: 0)])
        let t = iso(log.now)
        try makeDatabase(copilot.appending(path: "session-store.db"), CopilotStore.sessionsDDL + CopilotStore.session(recorded, at: t, turns: 1)
                         + CopilotStore.session(silent, at: t, turns: 1) + CopilotStore.session(idle, at: t, turns: 0))
        try log.save(recorded, in: copilot)
        func indexer() -> SessionIndexer {
            TestSandbox.sessionIndexer(cacheDirectory: home.appending(path: "cache"), claudeProjectsRoot: home.appending(path: "claude/projects"),
                           codexHome: home.appending(path: "codex"), antigravityRoots: [home.appending(path: "gemini/antigravity")],
                           openCodeDatabase: home.appending(path: "opencode/opencode.db"), copilotDatabase: copilot.appending(path: "session-store.db"),
                           cursorUserDirectory: home.appending(path: "none-cursor"))
        }
        let first = await indexer().pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        #expect(first.index.coverage[.copilot]?.note == "No token record for 1 session. Copilot CLI records usage per request from 1.0.69; before that only in the summary it writes when a session ends, and before 0.0.422 not at all.")
        #expect(first.index.sessions.first { $0.sessionId == recorded }?.usage.total == 110)

        var silentLog = CopilotLog()
        silentLog.start(silent, version: "1.0.54")
        silentLog.reply(model: "claude-sonnet-4.6", output: 5)
        silentLog.shutdown([.init(model: "claude-sonnet-4.6", requests: 1, input: 50, output: 5, cacheRead: 0, cacheWrite: 0)])
        try silentLog.save(silent, in: copilot)
        let second = await indexer().pass(previous: first.index, historyDays: 7, progress: { _ in })
        #expect(second.index.coverage[.copilot]?.note == nil, "a session nobody prompted spent nothing and needs no note")
    }

    @Test func theRunArithmeticOnItsOwn() {
        var run = CopilotEventLog.Run()
        run.messages = 2; run.messagesWithOutput = 2; run.messageOutput = 50
        let previous = ["m": CopilotModelCounts(requests: 1, input: 100, output: 100, observed: [.input, .output, .cacheRead, .cacheWrite])]
        let cumulative = ["m": CopilotModelCounts(requests: 3, input: 160, output: 150, observed: [.input, .output, .cacheRead, .cacheWrite])]
        let perRun = ["m": CopilotModelCounts(requests: 2, input: 60, output: 50, observed: [.input, .output, .cacheRead, .cacheWrite])]
        #expect(CopilotUsage.includesPrevious(cumulative, previous: previous, run: run))
        #expect(!CopilotUsage.includesPrevious(perRun, previous: previous, run: run))
        // A model the earlier total named and the later one does not cannot be a running total.
        #expect(!CopilotUsage.includesPrevious(["other": cumulative["m"]!], previous: previous, run: run))
        // Without per-message output, the request count decides.
        var bare = CopilotEventLog.Run()
        bare.messages = 2
        #expect(CopilotUsage.includesPrevious(cumulative, previous: previous, run: bare))
        #expect(!CopilotUsage.includesPrevious(perRun, previous: previous, run: bare))
        // A whole prompt read from a shutdown entry: caches inside the input, unless they cannot be.
        let inside = CopilotModelCounts(shutdownEntry: ["requests": ["count": 1, "cost": 1], "usage": ["inputTokens": 1_000, "outputTokens": 5, "cacheReadTokens": 700, "cacheWriteTokens": 200]])
        #expect(inside.input == 100)
        #expect(!inside.observed.contains(.reasoning), "`reasoningTokens` is optional in the schema; absent is not zero")
        let outside = CopilotModelCounts(shutdownEntry: ["requests": ["count": 1, "cost": 1], "usage": ["inputTokens": 3, "outputTokens": 5, "cacheReadTokens": 700, "cacheWriteTokens": 0, "reasoningTokens": 2]])
        #expect(outside.input == 3)
        #expect(outside.observed == [.input, .output, .cacheRead, .cacheWrite, .reasoning])
    }
}
