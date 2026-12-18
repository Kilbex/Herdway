import Testing
import Foundation
import SQLite3
@testable import Herdway

// MARK: - Q22: a record that was wrong when it was cached is found without re-reading everything
//
// The index reuses a record for as long as its source's size and mtime hold still, so a record built wrong — or
// a source rewritten under the same size and mtime — was kept for as long as the file sat there. The audit re-reads
// a rotating, budgeted sample of the restored records each scan and compares. These fixtures hold the four things
// that make that trustworthy: a planted error is found within the rotation's bound, the budget is the budget, the
// rotation survives a relaunch, and an identical re-read is never called a difference — for every agent and for
// both of Codex's read modes. Every agent root points into the sandbox; nothing here reads the Mac's own stores.

// MARK: Fixtures

nonisolated(unsafe) private let isoFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()
private func iso(_ d: Date) -> String { isoFormatter.string(from: d) }

/// A synthetic home. The indexer is handed every root, so an agent the test does not populate is simply absent.
private struct AuditHome {
    let root: URL
    var claudeProjects: URL { root.appending(path: "claude/projects") }
    var codexHome: URL { root.appending(path: "codex") }
    var antigravityRoot: URL { root.appending(path: "gemini/antigravity") }
    var openCode: URL { root.appending(path: "opencode/opencode.db") }
    var copilot: URL { root.appending(path: "copilot/session-store.db") }
    var cache: URL { root.appending(path: "cache") }

    init(_ purpose: String) {
        root = TestSandbox.tempDirectory(purpose)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    }

    /// A new indexer is a new launch: it knows nothing but the cache file.
    func indexer(_ policy: SessionAudit.Policy) -> SessionIndexer {
        TestSandbox.sessionIndexer(cacheDirectory: cache, claudeProjectsRoot: claudeProjects, codexHome: codexHome,
                       antigravityRoots: [antigravityRoot], openCodeDatabase: openCode, copilotDatabase: copilot,
                       cursorUserDirectory: root.appending(path: "none-cursor"), audit: policy)
    }

    // Claude Code

    static func claudeLines(session: String, cwd: String?, requests: Int, padding: Int = 0,
                            base: Date = Date().addingTimeInterval(-3_600)) -> String {
        let cwdField = cwd.map { #","cwd":"\#($0)""# } ?? ""
        var lines: [String] = []
        for i in 0..<requests {
            let t = base.addingTimeInterval(Double(i) * 60)
            lines.append(#"{"type":"user","timestamp":"\#(iso(t))","sessionId":"\#(session)"\#(cwdField),"version":"2.1.280","gitBranch":"main","parentUuid":null,"uuid":"u\#(i)","message":{"role":"user","content":"Prompt number \#(i)"}}"#)
            lines.append(#"{"type":"assistant","timestamp":"\#(iso(t.addingTimeInterval(5)))","sessionId":"\#(session)"\#(cwdField),"requestId":"req_\#(i)","parentUuid":"u\#(i)","uuid":"a\#(i)","effort":"high","message":{"id":"msg_\#(i)","model":"claude-opus-5-5","role":"assistant","stop_reason":"tool_use","content":[{"type":"text","text":"Reading"},{"type":"tool_use","id":"tu\#(i)","name":"Read","input":{"file_path":"/work/audit/file\#(i).swift"}}],"usage":{"input_tokens":\#(100 + i),"output_tokens":\#(40 + i),"cache_read_input_tokens":\#(1_000 * (i + 1)),"cache_creation_input_tokens":\#(200 + i)}}}"#)
            let content = "let value\(i) = \\\"x\\\"\\n" + String(repeating: "y", count: padding)
            lines.append(#"{"type":"user","timestamp":"\#(iso(t.addingTimeInterval(6)))","sessionId":"\#(session)"\#(cwdField),"parentUuid":"a\#(i)","uuid":"r\#(i)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu\#(i)","content":"\#(content)"}]}}"#)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    @discardableResult
    func claude(_ session: String, requests: Int = 3, cwd: String = "/work/audit", padding: Int = 0) throws -> URL {
        let dir = claudeProjects.appending(path: "-work-audit")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "\(session).jsonl")
        try Self.claudeLines(session: session, cwd: cwd, requests: requests, padding: padding).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// A spawned run under `parent`'s session folder. With no `cwd`, or one inside its own worktree, it has no
    /// project of its own and inherits its session's at the end of the pass — which a fresh parse never does.
    @discardableResult
    func claudeChild(_ agent: String, parent: String, cwd: String? = nil, meta: String? = nil) throws -> URL {
        let dir = claudeProjects.appending(path: "-work-audit/\(parent)/subagents")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "\(agent).jsonl")
        try Self.claudeLines(session: parent, cwd: cwd, requests: 2).write(to: url, atomically: true, encoding: .utf8)
        if let meta { try meta.write(to: dir.appending(path: "\(agent).meta.json"), atomically: true, encoding: .utf8) }
        return url
    }

    // Codex

    private func exec(_ db: URL, _ sql: String) throws {
        try FileManager.default.createDirectory(at: db.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        #expect(sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK, "\(sql)")
    }

    /// A thread whose rollout ends at `last` and whose own row says it was updated an hour before that, so the
    /// record's end is the rollout's and moving the row's date later changes nothing but the read mode.
    @discardableResult
    func codexThread(_ id: String, last: Date, turns: Int = 3, parent: String? = nil) throws -> URL {
        let t0 = last.addingTimeInterval(-Double(turns + 1) * 60)
        let parentField = parent.map { #","parent_thread_id":"\#($0)""# } ?? ""
        var lines = [#"{"timestamp":"\#(iso(t0))","type":"session_meta","payload":{"id":"\#(id)","timestamp":"\#(iso(t0))","cwd":"/work/codex","thread_source":"\#(parent == nil ? "user" : "subagent")"\#(parentField)}}"#]
        for j in 0..<turns {
            let t = iso(t0.addingTimeInterval(Double(j + 1) * 60))
            lines += [
                #"{"timestamp":"\#(t)","type":"turn_context","payload":{"model":"gpt-5.5","effort":"high"}}"#,
                #"{"timestamp":"\#(t)","type":"event_msg","payload":{"type":"user_message","message":"Task \#(j)"}}"#,
                #"{"timestamp":"\#(t)","type":"response_item","payload":{"type":"function_call","name":"exec","call_id":"c\#(j)","arguments":"{}"}}"#,
                #"{"timestamp":"\#(t)","type":"response_item","payload":{"type":"function_call_output","call_id":"c\#(j)","output":"done \#(j)"}}"#,
                #"{"timestamp":"\#(t)","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Turn \#(j)"}]}}"#,
            ]
        }
        let n = turns
        lines.append(#"{"timestamp":"\#(iso(last))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(1_000 * n),"cached_input_tokens":\#(400 * n),"output_tokens":\#(100 * n),"reasoning_output_tokens":\#(10 * n),"total_tokens":\#(1_100 * n)},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100,"total_tokens":1100},"model_context_window":258000}}}"#)
        return try codexRollout(id, lines: lines, first: t0, last: last, tokens: 1_100 * n, parent: parent)
    }

    /// Writes a rollout and its state-database row.
    @discardableResult
    func codexRollout(_ id: String, lines: [String], first t0: Date, last: Date, tokens n: Int, parent: String? = nil) throws -> URL {
        let dir = codexHome.appending(path: "sessions/2026/09/24")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "rollout-\(id).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        let db = codexHome.appending(path: "state_5.sqlite")
        try exec(db, """
            CREATE TABLE IF NOT EXISTS threads (id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
              updated_at INTEGER NOT NULL, source TEXT NOT NULL, cwd TEXT NOT NULL, title TEXT NOT NULL,
              tokens_used INTEGER NOT NULL DEFAULT 0, model TEXT, cli_version TEXT NOT NULL DEFAULT '', thread_source TEXT);
            INSERT INTO threads (id, rollout_path, created_at, updated_at, source, cwd, title, tokens_used, model, cli_version, thread_source)
              VALUES ('\(id)', '\(url.path)', \(Int(t0.timeIntervalSince1970)), \(Int(last.timeIntervalSince1970) - 3_600), 'cli', '/work/codex',
                      'Thread \(id)', \(n), 'gpt-5.5', '0.150.0', '\(parent == nil ? "user" : "subagent")');
            """)
        return url
    }

    /// Sets a row's age for read-mode fixtures without changing its rollout.
    func setCodexUpdatedAt(_ id: String, to date: Date) throws {
        try exec(codexHome.appending(path: "state_5.sqlite"), "UPDATE threads SET updated_at = \(Int(date.timeIntervalSince1970)) WHERE id = '\(id)';")
    }

    // Antigravity

    @discardableResult
    func antigravity(_ session: String, workspace: String = "/work/ag") throws -> URL {
        try AntigravityFixture.conversation(session, in: antigravityRoot,
                                            requests: [.init(input: 1_000, output: 80, cacheRead: 200, thinking: 30), .init(input: 900, output: 40)],
                                            tools: ["view_file"], workspace: workspace, created: Date().addingTimeInterval(-7_200))
    }

    // OpenCode

    func openCodeRows(_ rows: [(id: String, updated: Date)]) throws {
        var sql = "CREATE TABLE IF NOT EXISTS session (id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER, model TEXT, agent TEXT, cost REAL, tokens_input INTEGER, tokens_output INTEGER, tokens_reasoning INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER, parent_id TEXT);"
        for r in rows {
            let ms = Int(r.updated.timeIntervalSince1970 * 1_000)
            sql += "INSERT INTO session VALUES ('\(r.id)', '/work/oc', 'OpenCode \(r.id)', \(ms - 60_000), \(ms), 'gpt-5.5', 'build', 0.25, 500, 50, 5, 100, 10, NULL);"
        }
        try exec(openCode, sql)
    }

    // The cache

    /// Rewrites one cached record on disk, fingerprint untouched: the shape of a record that was wrong when it was
    /// written. Returns the record as it was.
    @discardableResult
    func corruptCachedRecord(_ sessionId: String, _ change: (inout SessionRecord) -> Void) throws -> SessionRecord {
        let url = cache.appending(path: SessionIndexer.cacheFileName)
        var idx = try #require(SessionIndexer.adoptableCache(try Data(contentsOf: url)))
        let i = try #require(idx.sessions.firstIndex { $0.sessionId == sessionId })
        let truth = idx.sessions[i]
        change(&idx.sessions[i])
        try #require(SessionIndexer.encodeCache(idx)).write(to: url, options: [.atomic])
        return truth
    }
}

/// Larger than any fixture, so every restored record is re-read.
private let everything = SessionAudit.Policy(maxRecords: 1_000, maxBytes: 1 << 40, suspectMismatches: 3)

private func withoutStamps(_ idx: SessionIndex) -> [String: SessionRecord] {
    Dictionary(uniqueKeysWithValues: idx.sessions.map { r -> (String, SessionRecord) in
        var r = r
        r.verifiedAt = nil
        return (r.id, r)
    })
}

// MARK: - The audit, end to end

@Suite(.sandboxedWrites)
struct SessionAuditTests {
    /// The property everything else rests on: re-reading an unchanged source with the reader and the read mode
    /// that built its record gives the record back, through the cache's own encode and decode, for every agent
    /// that has a file to re-read — a spawned Claude run whose project is inherited, a Codex thread read from its
    /// tail on purpose and a Codex child with a replayed prefix among them. Database rows are not re-read at all.
    @Test func identicalReReadsNeverCountAsMismatches() async throws {
        let home = AuditHome("audit-identical")
        let now = Date()
        try home.claude("11111111-aaaa", requests: 4)
        try home.claude("22222222-bbbb", requests: 2, cwd: "/work/other")
        try home.claude("33333333-cccc", requests: 1)
        try home.claudeChild("agent-a1", parent: "33333333-cccc", meta: #"{"agentType":"Explore","spawnDepth":1}"#)
        try home.claudeChild("agent-a2", parent: "33333333-cccc", cwd: "/work/audit/.claude/worktrees/wf_1",
                             meta: #"{"agentType":"general-purpose","spawnDepth":1,"worktreePath":"/work/audit/.claude/worktrees/wf_1"}"#)
        try home.codexThread("cx-recent", last: now.addingTimeInterval(-3_600))
        try home.codexThread("cx-child", last: now.addingTimeInterval(-1_800), parent: "cx-recent")
        try home.codexThread("cx-old", last: now.addingTimeInterval(-20 * 86_400))
        try home.antigravity("ag-1")
        try home.antigravity("ag-2", workspace: "/work/ag2")
        try home.openCodeRows([("oc-1", now.addingTimeInterval(-600)), ("oc-2", now.addingTimeInterval(-1_200))])

        let first = await home.indexer(.standard).pass(previous: SessionIndex(), historyDays: 30, progress: { _ in })
        #expect(first.auditedPaths.isEmpty, "a cold pass restores nothing, so it has nothing to re-read")
        let fileBacked = first.index.sessions.filter { !$0.transcriptPath.hasPrefix("db:") }
        #expect(fileBacked.count == 10)
        #expect(fileBacked.contains { $0.sessionId == "cx-old" && !$0.transcriptFullyParsed }, "the fixture needs a tail-read thread")
        #expect(fileBacked.contains { $0.sessionId == "cx-child" && $0.isChild })
        let inherited = try #require(fileBacked.first { $0.sessionId.hasSuffix("agent-a2") })
        #expect(inherited.associatedProjectPath == "/work/audit", "the fixture needs a run whose project comes from its session")
        #expect(inherited.projectPath == "/work/audit/.claude/worktrees/wf_1", "inherit organization without changing the working folder")

        let second = await home.indexer(everything).pass(previous: SessionIndex(), historyDays: 30, progress: { _ in })
        #expect(Set(second.auditedPaths) == Set(fileBacked.map(\.transcriptPath)))
        #expect(!second.auditedPaths.contains { $0.hasPrefix("db:") }, "a database row is rebuilt every pass; re-reading it reads the same row twice")
        for (agent, cov) in second.index.coverage {
            #expect((cov.audit?.repaired ?? 0) == 0, "\(agent.displayName): \(cov.audit?.differed ?? [])")
            #expect((cov.audit?.unreadable ?? 0) == 0)
        }
        #expect(second.index.coverage[.opencode]?.audit == nil)
        #expect(second.reindexed == 2, "only the two database rows are rebuilt; every file-backed record was restored")
        #expect(withoutStamps(second.index) == withoutStamps(first.index))
        #expect(second.detail.contains("10 re-verified"))
        #expect(!second.detail.contains("differed"))
        #expect(second.index.audit.scans == 1 && second.index.audit.checked == 10 && second.index.audit.repaired == 0)
    }

    /// Compare like with like. A thread read in full while it was recent, whose row has since aged past 14 days,
    /// would be read from its tail by the current rule — and a tail says less than a whole rollout. That is a
    /// difference in what was read, not in what the file says, and must not be reported as a mismatch.
    @Test func aThreadReadInFullIsStillComparedWithAFullReadAfterItsFourteenDays() async throws {
        let home = AuditHome("audit-codex-mode")
        let rollout = try home.codexThread("cx-aging", last: Date().addingTimeInterval(-3_600))
        let first = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 30, progress: { _ in })
        let built = try #require(first.index.sessions.first { $0.sessionId == "cx-aging" })
        #expect(built.transcriptFullyParsed)
        #expect(built.turns == 3)

        try home.setCodexUpdatedAt("cx-aging", to: Date().addingTimeInterval(-20 * 86_400))
        let thread = try #require(CodexSessions.threads(cutoff: Date().addingTimeInterval(-30 * 86_400), home: home.codexHome)
            .threads.first { $0.id == "cx-aging" })
        // Changing a row's date now invalidates its record. To simulate the same row crossing the fourteen-day
        // boundary as time passes, align only the fixture's dependency stamp with the aged row: its record
        // remains the earlier full read the audit must preserve. Ordinary metadata invalidation is exercised
        // by SessionAuditOctoberTests.codexMetadataChangesReindexAnUnchangedRollout.
        var agedCache = first.index
        agedCache.fileFingerprints[rollout.path] = "\(SessionIndexer.fingerprint(rollout)):\(SessionIndexer.stableHash(thread.stateFingerprint))"
        let second = await home.indexer(everything).pass(previous: agedCache, historyDays: 30, progress: { _ in })
        #expect(second.auditedPaths == [rollout.path], "a previously full reading is restored under the aged row's stamp")
        #expect(second.index.coverage[.codex]?.audit?.repaired == 0, "\(second.index.coverage[.codex]?.audit?.differed ?? [])")
        let kept = try #require(second.index.sessions.first { $0.sessionId == "cx-aging" })
        #expect(kept.transcriptFullyParsed, "the audit traded a full read for the tail the current rule would take")
        #expect(kept.turns == built.turns)

        // And the rule it overrides is real: by the current rule the same thread is read from its tail, which
        // the comparison would have called a difference.
        let byRule = try #require(CodexSessions.indexed(thread).record)
        #expect(!byRule.transcriptFullyParsed)
        #expect(SessionAudit.differences(cached: built, fresh: byRule).contains("read completeness"))
        let byMode = try #require(CodexSessions.indexed(thread, readInFull: true).record)
        #expect(SessionAudit.differences(cached: built, fresh: byMode).isEmpty)
    }

    /// The case the audit exists for: a record wrong in the cache while its source's size and mtime hold still.
    /// With two re-reads a scan, seven records are all re-read within four scans, so the planted error must be
    /// found and repaired by then — and until its turn, nothing else may have noticed it.
    @Test func aCorruptedRecordIsFoundAndRepairedWithinTheRotation() async throws {
        let home = AuditHome("audit-corrupted")
        let sessions = (0..<7).map { "\($0)0000000-rotation" }
        for (i, s) in sessions.enumerated() { try home.claude(s, requests: 2 + i % 3) }
        _ = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        let victim = sessions[5]
        let truth = try home.corruptCachedRecord(victim) { r in
            r.usage.input += 999_999
            r.usage.cacheRead = 0
            r.costEstimate = 0.01
        }

        let policy = SessionAudit.Policy(maxRecords: 2, maxBytes: 1 << 40, suspectMismatches: 3)
        let bound = (sessions.count + policy.maxRecords - 1) / policy.maxRecords
        let indexer = home.indexer(policy)   // a relaunch: the corrupted file is what it adopts
        var previous = SessionIndex()
        var repairedOn: Int?
        for scan in 1...bound {
            let pass = await indexer.pass(previous: previous, historyDays: 7, progress: { _ in })
            let record = try #require(pass.index.sessions.first { $0.sessionId == victim })
            if let audit = pass.index.coverage[.claude]?.audit, audit.repaired > 0 {
                repairedOn = scan
                #expect(audit.repaired == 1)
                #expect(audit.differed == ["cost", "usage"])
                #expect(!audit.rereadAll, "one difference is repaired where it stands")
                #expect(record.usage == truth.usage)
                #expect(record.costEstimate == truth.costEstimate)
                #expect(pass.index.fileFingerprints[record.transcriptPath] != nil, "a repaired record is reusable again")
                #expect(pass.reindexed == 0, "a repair is not a re-index: the phase line counted it as loaded")
                #expect(pass.detail.contains("1 cached Claude Code record differed from its unchanged source and was rebuilt (cost and usage)"))
                #expect(pass.index.audit.repaired == 1)
                #expect(pass.index.audit.lastRepair == "Claude Code: cost, usage")
                break
            }
            #expect(record.usage.input == truth.usage.input + 999_999, "scan \(scan): only the audit may notice this")
            previous = pass.index
        }
        #expect(repairedOn != nil, "the planted error survived \(bound) scans of a rotation that covers \(sessions.count) records in \(bound)")
    }

    /// Two re-reads a scan means two, however many records are waiting; and a byte budget smaller than the
    /// oldest transcript still re-reads that one transcript — alone — or it would never be verified at all.
    @Test func aPassReadsNoMoreThanItsBudget() async throws {
        let home = AuditHome("audit-budget")
        for i in 0..<6 { try home.claude("budget-\(i)", padding: 2_000) }
        _ = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })

        let byCount = await home.indexer(SessionAudit.Policy(maxRecords: 2, maxBytes: 1 << 40, suspectMismatches: 3))
            .pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        #expect(byCount.auditedPaths.count == 2)
        #expect(byCount.index.coverage[.claude]?.audit?.checked == 2)

        let byBytes = await home.indexer(SessionAudit.Policy(maxRecords: 100, maxBytes: 1, suspectMismatches: 3))
            .pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        #expect(byBytes.auditedPaths.count == 1, "the head is taken whatever it costs, and nothing after it fits")

        let off = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        #expect(off.auditedPaths.isEmpty)
        #expect(off.index.coverage[.claude]?.audit == nil)
        #expect(!off.detail.contains("re-verified"))
    }

    /// The rotation is carried by the records' own stamps in the cache file, so a launch continues where the
    /// last one stopped instead of re-reading the same few records every time the app starts.
    @Test func theRotationContinuesAcrossLaunches() async throws {
        let home = AuditHome("audit-rotation")
        let urls = try (0..<6).map { try home.claude("rotation-\($0)") }
        _ = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        let policy = SessionAudit.Policy(maxRecords: 2, maxBytes: 1 << 40, suspectMismatches: 3)
        var launches: [[String]] = []
        var last: SessionIndexer.Pass?
        for _ in 0..<3 {
            let pass = await home.indexer(policy).pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
            #expect(pass.auditedPaths.count == 2)
            launches.append(pass.auditedPaths)
            last = pass
        }
        #expect(Set(launches.flatMap { $0 }) == Set(urls.map(\.path)), "three launches of two re-reads cover six records: \(launches)")
        // Every record the cold pass built carries its stamp, so the first launch breaks the tie by path.
        #expect(launches[0] == Array(urls.map(\.path).sorted().prefix(2)))
        #expect(last?.index.audit.periodScans == 3)
        #expect(last?.index.audit.candidates == 6)
        #expect(last?.index.audit.scans == 3, "the ledger is carried across launches in the cache header")
    }

    /// A sample that differs this often says the agent's cache is wrong in general, not in the records the
    /// rotation happened to reach — so every cached record of that agent is read again, on the same scan.
    @Test func anAgentWideMismatchTriggersAFullReRead() async throws {
        let home = AuditHome("audit-suspect")
        let names = (0..<8).map { "suspect-\($0)" }
        for n in names { try home.claude(n) }
        try home.antigravity("ag-quiet")
        _ = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        for n in names { try home.corruptCachedRecord(n) { $0.turns += 7 } }

        let pass = await home.indexer(SessionAudit.Policy(maxRecords: 3, maxBytes: 1 << 40, suspectMismatches: 3))
            .pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        let audit = try #require(pass.index.coverage[.claude]?.audit)
        #expect(audit.rereadAll)
        #expect(audit.checked == 8, "the sample of three, then the other five")
        #expect(audit.repaired == 8)
        #expect(audit.differed == ["turns"])
        #expect(pass.index.sessions.filter { $0.agent == .claude }.allSatisfy { $0.turns == 3 })
        #expect(pass.index.coverage[.antigravity]?.audit == nil, "the re-read is the suspect agent's, not everyone's")
        #expect(pass.detail.contains("Claude Code's cache failed its audit, so all 8 of its cached records were read again"))
        #expect(pass.index.audit.rereadAll == 1)

        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: pass.index, forecasts: [:], bench: [:],
                                                     disk: DiskReport(), environment: [:])
        let finding = try #require(findings.first { $0.id == "sessions.cache.audit.claude" })
        #expect(finding.severity == .medium)
        #expect(finding.detail.contains("may have been wrong"))
        #expect(finding.fixes.isEmpty, "there is nothing for the person to do: the scan already repaired it")
    }

    /// Below the threshold a difference is repaired where it stands and the rest of the cache is left to the
    /// rotation.
    @Test func twoDifferencesAreRepairedWithoutRereadingTheRest() async throws {
        let home = AuditHome("audit-below-threshold")
        let names = (0..<8).map { "below-\($0)" }
        for n in names { try home.claude(n) }
        _ = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        // The first two by path, so the sample reaches them.
        for n in names.sorted().prefix(2) { try home.corruptCachedRecord(n) { $0.models = ["claude-haiku-5"] } }
        let pass = await home.indexer(SessionAudit.Policy(maxRecords: 4, maxBytes: 1 << 40, suspectMismatches: 3))
            .pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        let audit = try #require(pass.index.coverage[.claude]?.audit)
        #expect(audit.checked == 4)
        #expect(audit.repaired == 2)
        #expect(audit.differed == ["models"])
        #expect(!audit.rereadAll)
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: pass.index, forecasts: [:], bench: [:],
                                                     disk: DiskReport(), environment: [:])
        #expect(findings.first { $0.id == "sessions.cache.audit.claude" }?.severity == .low)
    }

    /// A re-read the source refuses is not a difference. It is what a failed read on the main path is: the last
    /// complete record stays, its fingerprint goes, the totals are marked as possibly stale, and the next scan
    /// reads the file again — which it would otherwise never do, because stat still answers for a file whose
    /// read is refused.
    @Test func aReReadTheSourceRefusesKeepsTheRecordAndRetriesIt() async throws {
        let home = AuditHome("audit-unreadable")
        let url = try home.claude("blocked-audit")
        let first = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        let truth = try #require(first.index.sessions.first { $0.transcriptPath == url.path })

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        let indexer = home.indexer(everything)
        let failed = await indexer.pass(previous: first.index, historyDays: 7, progress: { _ in })
        #expect(failed.auditedPaths == [url.path])
        let audit = try #require(failed.index.coverage[.claude]?.audit)
        #expect(audit.unreadable == 1)
        #expect(audit.repaired == 0)
        #expect(failed.index.coverage[.claude]?.sourceReadIncomplete == true)
        #expect(failed.index.coverage[.claude]?.note?.contains("could not be re-read by the cache audit") == true)
        #expect(failed.index.fileFingerprints[url.path] == nil)
        var held = try #require(failed.index.sessions.first { $0.transcriptPath == url.path })
        held.verifiedAt = truth.verifiedAt
        #expect(held == truth, "the last complete record is kept as it was")

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        GuardedIO.state.beginScan()
        let recovered = await indexer.pass(previous: failed.index, historyDays: 7, progress: { _ in })
        #expect(recovered.reindexed == 1)
        #expect(recovered.index.fileFingerprints[url.path] != nil)
        #expect(recovered.index.coverage[.claude]?.sourceReadIncomplete != true)
    }
}

// MARK: - The pieces, without a store

@Suite struct SessionAuditRuleTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func entry(_ path: String, age: Double?, mb: Int64) -> SessionAudit.Entry {
        SessionAudit.Entry(path: path, verifiedAt: age.map { t0.addingTimeInterval(-$0) }, bytes: mb << 20)
    }
    private func policy(_ records: Int, _ megabytes: Int64) -> SessionAudit.Policy {
        SessionAudit.Policy(maxRecords: records, maxBytes: megabytes << 20, suspectMismatches: 3)
    }

    @Test func theSampleTakesTheOldestFirstAndBreaksTiesByPath() {
        let entries = [entry("/c", age: 10, mb: 1), entry("/a", age: 10, mb: 1), entry("/b", age: 50, mb: 1),
                       entry("/never", age: nil, mb: 1), entry("/d", age: 5, mb: 1)]
        #expect(SessionAudit.select(entries, policy: policy(3, 1 << 20)).map(\.path) == ["/never", "/b", "/a"])
        #expect(SessionAudit.select(entries, policy: .off).isEmpty)
    }

    @Test func theByteBudgetPassesOverWhatDoesNotFitButAlwaysTakesTheHead() {
        let sized = [entry("/1", age: 40, mb: 10), entry("/2", age: 30, mb: 8), entry("/3", age: 20, mb: 1), entry("/4", age: 10, mb: 1)]
        #expect(SessionAudit.select(sized, policy: policy(10, 12)).map(\.path) == ["/1", "/3", "/4"])
        let huge = [entry("/big", age: 40, mb: 50), entry("/s1", age: 30, mb: 1), entry("/s2", age: 20, mb: 1)]
        #expect(SessionAudit.select(huge, policy: policy(10, 12)).map(\.path) == ["/big"])
    }

    /// The period is what the ledger reports and what `OPEN_QUESTIONS.md` quotes, so it is simulated: the byte
    /// budget makes it depend on the order, and a large transcript is only ever taken at the head.
    @Test func theRotationPeriodIsSimulated() {
        let ten = (0..<10).map { entry("/p\($0)", age: nil, mb: 1) }
        #expect(SessionAudit.period(ten, policy: policy(3, 1 << 20)) == 4)
        let fives = (0..<4).map { entry("/f\($0)", age: nil, mb: 5) }
        #expect(SessionAudit.period(fives, policy: policy(10, 12)) == 2)
        let bigs = (0..<3).map { entry("/b\($0)", age: nil, mb: 50) }
        #expect(SessionAudit.period(bigs, policy: policy(10, 12)) == 3)
        #expect(SessionAudit.period([], policy: .standard) == 0)
        #expect(SessionAudit.period(ten, policy: .off) == nil)
    }

    private func record(_ path: String) -> SessionRecord {
        SessionRecord(agent: .claude, sessionId: "s", projectPath: "/work/p", title: "A title", firstPrompt: "A title",
                      startedAt: t0, endedAt: t0.addingTimeInterval(60), models: ["claude-opus-5-5"],
                      usage: TokenUsage(input: 10, output: 5, cacheRead: 100, cacheWrite5m: 20), costEstimate: 0.5,
                      turns: 2, userMessages: 1, toolCalls: ["Read": 1], toolResultChars: ["Read": 40], skillsInvoked: [:],
                      agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: 130, lastContextTokens: 140,
                      contextWindow: 200_000, transcriptPath: path, transcriptBytes: 1_000, cliVersion: "2.1.280",
                      gitBranch: "main", isSubagent: false, source: nil, resumeCommand: "claude --resume s")
    }

    @Test func differencesNameTheFieldsThatMovedAndIgnoreWhatAPassDerives() {
        let cached = record("/t.jsonl")
        #expect(SessionAudit.differences(cached: cached, fresh: cached).isEmpty)

        var derived = cached
        derived.verifiedAt = t0
        derived.childUsage = TokenUsage(input: 5_000)
        derived.childCost = 3
        derived.childCount = 4
        #expect(SessionAudit.differences(cached: derived, fresh: cached).isEmpty, "a pass's own roll-up and stamp are not the source's")

        var usage = cached; usage.usage.cacheWrite1h = 7
        #expect(SessionAudit.differences(cached: cached, fresh: usage) == ["usage"])
        var cost = cached; cost.costEstimate = nil
        #expect(SessionAudit.differences(cached: cached, fresh: cost) == ["cost"])
        var ended = cached; ended.endedAt = nil
        #expect(SessionAudit.differences(cached: cached, fresh: ended) == ["timestamps"])
        var partial = cached; partial.transcriptFullyParsed = false; partial.turns = 0
        #expect(SessionAudit.differences(cached: cached, fresh: partial) == ["turns", "read completeness"])
        var titled = cached; titled.title = "Another"
        #expect(SessionAudit.differences(cached: cached, fresh: titled) == ["labels"])
        var sized = cached; sized.transcriptBytes = 2_000
        #expect(SessionAudit.differences(cached: cached, fresh: sized) == ["other"], "a field no group names is still compared")

        // Organization is derived, but even a spawned run's working folder remains source evidence.
        var child = cached; child.parentSessionId = "parent"; child.projectPath = ""
        var inheritedChild = child
        inheritedChild.projectAssociation = ProjectAssociation(location: .folder("/work/p"), evidence: .parent)
        #expect(SessionAudit.differences(cached: inheritedChild, fresh: child).isEmpty)
        inheritedChild.projectPath = "/work/wrong"
        #expect(SessionAudit.differences(cached: inheritedChild, fresh: child) == ["project"])
        var ownProject = cached; ownProject.projectPath = "/work/elsewhere"
        #expect(SessionAudit.differences(cached: cached, fresh: ownProject) == ["project"], "a session's own project is compared")
    }

    /// The build before this one wrote no stamps, no ledger and no audit coverage. Its cache must still decode,
    /// so that its refusal — if it is refused — names the build rather than calling the file unreadable; and
    /// nothing here renames the file, which only a shape older files cannot decode would justify.
    @Test func aCacheWrittenBeforeTheAuditStillDecodesAndTheHeaderCarriesTheLedger() throws {
        var idx = SessionIndex()
        var r = record("/work/p/a.jsonl")
        r.verifiedAt = t0
        idx.sessions = [r]
        idx.priceTableVersion = Pricing.tableVersion
        var cov = SessionCoverage()
        cov.audit = SessionAuditCoverage(checked: 3, repaired: 1, differed: ["usage"])
        idx.coverage[.claude] = cov
        idx.audit.scans = 4
        idx.audit.checked = 90
        idx.audit.periodScans = 12
        let bytes = try #require(SessionIndexer.encodeCache(idx))
        let back = try #require(SessionIndexer.adoptableCache(bytes))
        #expect(back.audit == idx.audit, "the header is written by hand; the ledger has to be in it")
        #expect(back.sessions.first?.verifiedAt == t0)
        #expect(back.coverage[.claude]?.audit == cov.audit)

        func strip(_ value: Any) -> Any {
            if let object = value as? [String: Any] {
                return object.filter { $0.key != "audit" && $0.key != "verifiedAt" }.mapValues(strip)
            }
            if let array = value as? [Any] { return array.map(strip) }
            return value
        }
        let older = try JSONSerialization.data(withJSONObject: strip(try JSONSerialization.jsonObject(with: bytes)))
        #expect(!String(decoding: older, as: UTF8.self).contains("verifiedAt"))
        let decoded = try #require(SessionIndexer.adoptableCache(older))
        #expect(decoded.audit == SessionAuditLedger())
        #expect(decoded.sessions.first?.verifiedAt == nil)
        #expect(decoded.coverage[.claude]?.audit == nil)
        #expect(SessionIndexer.cacheFileName == "sessions-v19.json")
    }
}

// MARK: - Where it is said

@MainActor
@Suite(.sandboxedWrites) struct SessionAuditReportingTests {
    private func index(_ audit: SessionAuditCoverage) -> SessionIndex {
        var idx = SessionIndex()
        var cov = SessionCoverage()
        cov.audit = audit
        idx.coverage[.claude] = cov
        idx.audit.record([.claude: audit], at: Date(timeIntervalSince1970: 1_790_000_000))
        idx.audit.candidates = 2_962
        idx.audit.periodScans = 140
        return idx
    }

    @Test func thePhaseLineTheDoctorAndTheReportCarryARepair() async throws {
        let idx = index(SessionAuditCoverage(checked: 24, repaired: 2, differed: ["cost", "usage"]))
        let detail = SessionIndexer.Pass(index: idx).detail
        #expect(detail.contains("24 re-verified"))
        #expect(detail.contains("2 cached Claude Code records differed from their unchanged source and were rebuilt (cost and usage)"))

        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: idx, forecasts: [:], bench: [:],
                                                     disk: DiskReport(), environment: [:])
        let finding = try #require(findings.first { $0.id == "sessions.cache.audit.claude" })
        #expect(finding.severity == .low, "already repaired: worth knowing, not worth the badge")
        #expect(finding.detail.contains("(cost and usage)"))
        #expect(finding.detail.contains("every cached record within 140 scans"))

        let model = AppModel()
        model.sessions = idx
        let text = DiagnosticReport.render(model.diagnosticReportInput(crashes: []))
        #expect(text.contains("Cache audit 24 re-verified last scan, 2 differed"))
        #expect(text.contains("last difference 2026-09-21 (Claude Code: cost, usage)"))
        #expect(text.contains("every one of 2,962 cached records re-read within 140 scans"))
    }

    @Test func aQuietAuditIsCountedAndRaisesNothing() async {
        let idx = index(SessionAuditCoverage(checked: 24))
        #expect(SessionIndexer.Pass(index: idx).detail.hasSuffix("· 24 re-verified"))
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: idx, forecasts: [:], bench: [:],
                                                     disk: DiskReport(), environment: [:])
        #expect(!findings.contains { $0.id.hasPrefix("sessions.cache.audit") })
        #expect(DiagnosticReport.render(DiagnosticReportInput()).contains("Cache audit no cached record re-read yet"))
    }
}

// MARK: - What it costs (opt-in measurement)
//
// Not part of the suite: it writes ~250 MB of fixtures and times passes, so it runs only when asked —
// `TEST_RUNNER_HERDWAY_MEASURE_AUDIT=1 xcodebuild … test -only-testing:HerdwayTests/SessionAuditCostMeasurement`.
// The fixtures are shaped like this Mac's transcripts (tool output of 200 B – 24 KB of escaped code, Codex
// reasoning blobs, rate-limit blocks on every counter) and sized like its cache: every re-read of 2,962 records
// on 2026-09-24 would cost 3,499 MB, 57 % of it Claude transcripts read whole, 31 % Codex rollouts read whole and
// 12 % Codex tails. `Policy.standard` and the numbers quoted beside it come from this.

/// Seeded, so a measurement can be repeated byte for byte.
private struct Xorshift: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return state
    }
    /// Log-uniform between the two bounds: tool output is mostly short with a long tail.
    mutating func logUniform(_ low: Double, _ high: Double) -> Int {
        Int(exp(Double.random(in: log(low)...log(high), using: &self)))
    }
}

private enum RealisticText {
    /// JSON-escaped, code-shaped text of about `n` characters, the way a Read or Bash result carries it: mostly
    /// ASCII, an escaped newline every 50-odd characters, a quoted string now and then, and the occasional
    /// character outside ASCII that sends `String.count` down its slow path.
    static func code(_ n: Int, _ rng: inout Xorshift) -> String {
        let words = ["func", "let", "var", "return", "guard", "else", "if", "for", "in", "self", "try", "await", "nil",
                     "{", "}", "(", ")", "=", "==", "+=", "0", "42", "count", "index", "records", "fingerprint", "value",
                     "path", "String", "Int", "Date", "URL", "// comment", "sessions", "transcript", "usage", "cost"]
        var s = ""
        s.reserveCapacity(n + 32)
        var column = 0
        while s.utf8.count < n {
            let roll = rng.next() % 100
            if column > 48, roll < 30 { s += "\\n    "; column = 4; continue }
            if roll < 4 { s += #"\"text\" "#; column += 8; continue }
            if roll == 99, rng.next() % 8 == 0 { s += "→ "; column += 2; continue }
            let w = words[Int(rng.next() % UInt64(words.count))]
            s += w + " "
            column += w.utf8.count + 1
        }
        return s
    }
    static func base64(_ n: Int, _ rng: inout Xorshift) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        return String((0..<n).map { _ in alphabet[Int(rng.next() % 64)] })
    }
}

private extension AuditHome {
    /// A Claude Code transcript of about `bytes`.
    @discardableResult
    func claudeRealistic(_ session: String, bytes: Int, seed: UInt64) throws -> URL {
        var rng = Xorshift(state: seed | 1)
        let dir = claudeProjects.appending(path: "-work-measure")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "\(session).jsonl")
        var out = ""
        out.reserveCapacity(bytes + 64 << 10)
        var i = 0
        let base = Date().addingTimeInterval(-3_600)
        while out.utf8.count < bytes {
            let t = base.addingTimeInterval(Double(i))
            let head = #""timestamp":"\#(iso(t))","sessionId":"\#(session)","cwd":"/work/measure","version":"2.1.280","gitBranch":"main""#
            if i % 5 == 0 {
                out += #"{"type":"user",\#(head),"parentUuid":"p\#(i)","uuid":"q\#(i)","message":{"role":"user","content":"\#(RealisticText.code(200, &rng))"}}"# + "\n"
            }
            out += #"{"type":"assistant",\#(head),"requestId":"req_\#(i)","parentUuid":"q\#(i)","uuid":"a\#(i)","effort":"max","message":{"id":"msg_\#(i)","model":"claude-opus-5-5","role":"assistant","stop_reason":"tool_use","content":[{"type":"text","text":"\#(RealisticText.code(rng.logUniform(200, 1_200), &rng))"},{"type":"tool_use","id":"tu\#(i)","name":"\#(i % 3 == 0 ? "Read" : "Bash")","input":{"file_path":"/work/measure/Sources/File\#(i % 40).swift","command":"\#(RealisticText.code(80, &rng))"}}],"usage":{"input_tokens":\#(10 + i % 7),"output_tokens":\#(200 + i % 900),"cache_read_input_tokens":\#(40_000 + 300 * i),"cache_creation_input_tokens":\#(500 + i % 3_000),"cache_creation":{"ephemeral_1h_input_tokens":\#(i % 2 == 0 ? 0 : 400)},"output_tokens_details":{"thinking_tokens":\#(i % 500)}}}}"# + "\n"
            // Claude Code repeats a Read's file and a Bash command's output under the line's own `toolUseResult`,
            // which the reader steps over; about half of a real transcript's bytes are that copy.
            let result = RealisticText.code(rng.logUniform(200, 24_000), &rng)
            let copy = i % 3 == 0 ? #"{"type":"text","file":{"filePath":"/work/measure/Sources/File\#(i % 40).swift","content":"\#(result)"}}"#
                                  : #"{"stdout":"\#(result)","stderr":"","interrupted":false}"#
            out += #"{"type":"user",\#(head),"parentUuid":"a\#(i)","uuid":"r\#(i)","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu\#(i)","content":"\#(result)"}]},"toolUseResult":\#(copy)}"# + "\n"
            if i % 7 == 3 {
                out += #"{"type":"attachment",\#(head),"parentUuid":"r\#(i)","uuid":"x\#(i)","attachment":{"type":"edited_text_file","filename":"/work/measure/Sources/File\#(i % 40).swift","snippet":"\#(RealisticText.code(rng.logUniform(1_000, 8_000), &rng))"}}"# + "\n"
            }
            i += 1
        }
        try out.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// A Codex rollout of about `bytes`, ending at `last`.
    @discardableResult
    func codexRealistic(_ id: String, bytes: Int, last: Date, seed: UInt64) throws -> URL {
        var rng = Xorshift(state: seed | 1)
        let t0 = last.addingTimeInterval(-3_600)
        var lines = [#"{"timestamp":"\#(iso(t0))","type":"session_meta","payload":{"id":"\#(id)","timestamp":"\#(iso(t0))","cwd":"/work/measure","originator":"codex_cli_rs","cli_version":"0.150.0","thread_source":"user","base_instructions":{"text":"\#(RealisticText.code(6_000, &rng))"}}}"#]
        var size = lines[0].utf8.count
        var j = 0
        while size < bytes {
            let t = iso(t0.addingTimeInterval(Double(j)))
            let turn = [
                #"{"timestamp":"\#(t)","type":"turn_context","payload":{"cwd":"/work/measure","approval_policy":"on-request","sandbox_policy":{"type":"workspace-write"},"model":"gpt-5.5","effort":"high","summary":"auto","user_instructions":"\#(RealisticText.code(1_200, &rng))"}}"#,
                #"{"timestamp":"\#(t)","type":"event_msg","payload":{"type":"user_message","message":"\#(RealisticText.code(200, &rng))","images":[]}}"#,
                #"{"timestamp":"\#(t)","type":"response_item","payload":{"type":"reasoning","summary":[],"content":null,"encrypted_content":"\#(RealisticText.base64(rng.logUniform(1_000, 6_000), &rng))"}}"#,
                #"{"timestamp":"\#(t)","type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{}","call_id":"call_\#(j)"}}"#,
                #"{"timestamp":"\#(t)","type":"response_item","payload":{"type":"function_call_output","call_id":"call_\#(j)","output":"\#(RealisticText.code(rng.logUniform(200, 16_000), &rng))"}}"#,
                #"{"timestamp":"\#(t)","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"\#(RealisticText.code(500, &rng))"}]}}"#,
                #"{"timestamp":"\#(t)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(50_000 * (j + 1)),"cached_input_tokens":\#(40_000 * (j + 1)),"output_tokens":\#(900 * (j + 1)),"reasoning_output_tokens":\#(300 * (j + 1)),"total_tokens":\#(50_900 * (j + 1))},"last_token_usage":{"input_tokens":50000,"cached_input_tokens":40000,"output_tokens":900,"reasoning_output_tokens":300,"total_tokens":50900},"model_context_window":258400},"rate_limits":{"limit_id":"codex","primary":{"used_percent":\#(j % 100).0,"window_minutes":300,"resets_at":\#(Int(last.timeIntervalSince1970) + 7_200)},"secondary":{"used_percent":\#(j % 60).0,"window_minutes":10080,"resets_at":\#(Int(last.timeIntervalSince1970) + 86_400)},"plan_type":"pro"}}}"#,
            ]
            size += turn.reduce(0) { $0 + $1.utf8.count + 1 }
            lines += turn
            j += 1
        }
        return try codexRollout(id, lines: lines, first: t0, last: last, tokens: 50_900 * j)
    }
}

@Suite(.sandboxedWrites, .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_MEASURE_AUDIT"] == "1"))
struct SessionAuditCostMeasurement {
    private func seconds(_ body: () async -> Void) async -> Double {
        let start = ContinuousClock.now
        await body()
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
    private func median(_ xs: [Double]) -> Double { xs.sorted()[xs.count / 2] }

    /// Milliseconds per megabyte re-read, per reader, through the pass itself: the same fixture scanned with the
    /// audit off and with a budget that re-reads every record, alternated, medians compared.
    @Test func whatReReadingCostsPerMegabyte() async throws {
        let mb = 1 << 20
        let now = Date()
        let claude = AuditHome("measure-claude")
        for i in 0..<24 { try claude.claudeRealistic("claude-\(i)", bytes: 2 * mb, seed: UInt64(i + 1)) }
        let codexFull = AuditHome("measure-codex-full")
        for i in 0..<24 { try codexFull.codexRealistic("full-\(i)", bytes: 2 * mb, last: now.addingTimeInterval(-3_600), seed: UInt64(100 + i)) }
        let codexTail = AuditHome("measure-codex-tail")
        for i in 0..<48 { try codexTail.codexRealistic("tail-\(i)", bytes: mb, last: now.addingTimeInterval(-20 * 86_400), seed: UInt64(200 + i)) }

        for (name, home, count) in [("claude, whole file", claude, 24), ("codex, whole file", codexFull, 24), ("codex, 256 KB tail", codexTail, 48)] {
            let cold = await seconds { _ = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 30, progress: { _ in }) }
            var off: [Double] = [], on: [Double] = []
            var reread: Int64 = 0
            for _ in 0..<5 {
                off.append(await seconds { _ = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 30, progress: { _ in }) })
                var audited: SessionIndexer.Pass?
                on.append(await seconds { audited = await home.indexer(everything).pass(previous: SessionIndex(), historyDays: 30, progress: { _ in }) })
                #expect(audited?.auditedPaths.count == count)
                #expect(audited?.index.coverage.values.allSatisfy { ($0.audit?.repaired ?? 0) == 0 } == true)
                reread = SessionAudit.entries(audited?.index ?? SessionIndex()).reduce(0) { $0 + $1.bytes }
            }
            let ms = (median(on) - median(off)) * 1_000
            let megabytes = Double(reread) / Double(mb)
            print(String(format: "AUDIT-MEASURE %@: %ld records, %.1f MB re-read · cold pass %.0f ms · cached pass %.0f ms · with every record re-read %.0f ms · audit %.0f ms = %.2f ms/MB",
                         name, count, megabytes, cold * 1_000, median(off) * 1_000, median(on) * 1_000, ms, ms / megabytes))
        }
    }

    /// A transcript larger than the budget is re-read alone when it reaches the head of the rotation. One core
    /// reads it, so this is the scan that pays the most: this Mac's largest are 37.8 MB (Claude) and 57.6 MB
    /// (a Codex rollout read in full).
    @Test func whatALargeTranscriptCostsAtTheHead() async throws {
        let mb = 1 << 20
        let alone = SessionAudit.Policy(maxRecords: 1, maxBytes: 1, suspectMismatches: 3)
        for (name, size) in [("claude", 32 * mb), ("codex", 48 * mb)] {
            let home = AuditHome("measure-large-\(name)")
            if name == "claude" { try home.claudeRealistic("large", bytes: size, seed: 7) }
            else { try home.codexRealistic("large", bytes: size, last: Date().addingTimeInterval(-3_600), seed: 8) }
            _ = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 30, progress: { _ in })
            var off: [Double] = [], on: [Double] = []
            for _ in 0..<3 {
                off.append(await seconds { _ = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 30, progress: { _ in }) })
                var pass: SessionIndexer.Pass?
                on.append(await seconds { pass = await home.indexer(alone).pass(previous: SessionIndex(), historyDays: 30, progress: { _ in }) })
                #expect(pass?.auditedPaths.count == 1)
            }
            let ms = (median(on) - median(off)) * 1_000
            print(String(format: "AUDIT-MEASURE one %@ transcript of %.0f MB re-read alone: %.0f ms = %.2f ms/MB on one core",
                         name, Double(size) / Double(mb), ms, ms / (Double(size) / Double(mb))))
        }
    }

    /// The default budget end to end, on a store mixed the way this Mac's is by bytes: Claude transcripts read
    /// whole, Codex rollouts read whole, and Codex tails.
    @Test func whatTheDefaultBudgetCostsPerScan() async throws {
        let mb = 1 << 20
        let now = Date()
        let home = AuditHome("measure-mixed")
        var rng = Xorshift(state: 0x9E37_79B9_7F4A_7C15)
        for i in 0..<40 { try home.claudeRealistic("mixed-claude-\(i)", bytes: rng.logUniform(100_000, 6_000_000), seed: UInt64(300 + i)) }
        for i in 0..<20 { try home.codexRealistic("mixed-full-\(i)", bytes: rng.logUniform(200_000, 6_000_000), last: now.addingTimeInterval(-3_600), seed: UInt64(400 + i)) }
        for i in 0..<60 { try home.codexRealistic("mixed-tail-\(i)", bytes: rng.logUniform(300_000, 3_000_000), last: now.addingTimeInterval(-20 * 86_400), seed: UInt64(500 + i)) }
        _ = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 30, progress: { _ in })

        var off: [Double] = [], on: [Double] = [], sampled: [Int64] = [], counts: [Int] = []
        for _ in 0..<9 {
            off.append(await seconds { _ = await home.indexer(.off).pass(previous: SessionIndex(), historyDays: 30, progress: { _ in }) })
            var pass: SessionIndexer.Pass?
            on.append(await seconds { pass = await home.indexer(.standard).pass(previous: SessionIndex(), historyDays: 30, progress: { _ in }) })
            let rotation = Dictionary(uniqueKeysWithValues: SessionAudit.entries(pass?.index ?? SessionIndex()).map { ($0.path, $0.bytes) })
            sampled.append((pass?.auditedPaths ?? []).reduce(0) { $0 + (rotation[$1] ?? 0) })
            counts.append(pass?.auditedPaths.count ?? 0)
        }
        let ms = (median(on) - median(off)) * 1_000
        print(String(format: "AUDIT-MEASURE default budget (%ld records, %ld MiB): median sample %ld records / %.1f MB · cached pass %.0f ms · with the audit %.0f ms · audit %.0f ms = %.1f%% of a 4.7 s cached scan",
                     SessionAudit.Policy.standard.maxRecords, Int(SessionAudit.Policy.standard.maxBytes >> 20),
                     counts.sorted()[counts.count / 2], Double(sampled.sorted()[sampled.count / 2]) / Double(mb),
                     median(off) * 1_000, median(on) * 1_000, ms, ms / 47))

        // The rotation's own bookkeeping at this Mac's size: 3,000 entries, sizes drawn to its distribution
        // (median 262 KB, p90 2.4 MB).
        var sizes = Xorshift(state: 22)
        let entries = (0..<3_000).map { i -> SessionAudit.Entry in
            let u1 = max(Double.random(in: 0..<1, using: &sizes), 1e-12), u2 = Double.random(in: 0..<1, using: &sizes)
            let normal = sqrt(-2 * log(u1)) * cos(2 * .pi * u2)
            return SessionAudit.Entry(path: String(format: "/p/%05d", i), verifiedAt: nil, bytes: Int64(exp(12.48 + 1.73 * normal)))
        }
        var period: Int?
        let periodSeconds = await seconds { period = SessionAudit.period(entries, policy: .standard) }
        print(String(format: "AUDIT-MEASURE period over 3,000 entries: %ld scans, computed in %.1f ms", period ?? -1, periodSeconds * 1_000))
    }
}
