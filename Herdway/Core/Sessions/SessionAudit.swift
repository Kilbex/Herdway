import Foundation

// MARK: - Re-reading what the cache says it already knows (Q22)
//
// The session index reuses a record whenever its source's size and mtime are unchanged. That rule is what makes
// a cached scan cost 4.7 s instead of 20.0 s on this Mac, and it is also why a record that was wrong when it was
// written stays wrong for as long as its bytes sit still: nothing reads the file again. The build stamp
// (`SessionIndex.builtBy`) retires records another build's readers wrote, and a streamed read that stops before
// EOF no longer leaves a reusable fingerprint (round 13); neither can see a record that came out incomplete or
// wrong *without* a detected read failure — a file rewritten under the same size and mtime (a restore that
// preserves times, a sync tool, a clock step), a Claude sub-agent's `.meta.json` sidecar that changed after its
// transcript, an input outside the fingerprint that moved.
//
// So every scan re-reads a bounded sample of the records it restored, with the reader and the read mode that
// built them, and compares. Oldest verification first, ties by path, so the sample rotates through the whole
// cache and every cached record is read again within a bounded number of scans; the stamp that orders it
// (`SessionRecord.verifiedAt`) lives in the cache, so the rotation continues across launches. A record that
// differs is replaced with what its source produces now; an agent whose sample differs `suspectMismatches`
// times in one scan is not repaired one record at a time — every cached record of it is read again on that scan.
//
// Measured budget (2026-09-24, `SessionAuditTests` fixtures on this Mac): see `Policy.standard`.

enum SessionAudit {
    /// How much of the cache one scan may re-read, and when a sample says an agent's whole cache is suspect.
    struct Policy: Sendable, Equatable {
        /// Cached records re-read per scan, at most.
        var maxRecords: Int
        /// Bytes of source those re-reads may cost per scan, at most — except that the oldest candidate is always
        /// taken: a transcript larger than the budget would otherwise never be verified at all.
        var maxBytes: Int64
        /// Records of one agent that differ in one scan's sample, from which every cached record of that agent is
        /// read again on the same scan. A healthy cache differs in none: the readers are deterministic and
        /// `identicalReReadsNeverCountAsMismatches` holds every agent to it.
        var suspectMismatches: Int

        static let standard = Policy(maxRecords: 48, maxBytes: 12 << 20, suspectMismatches: 3)
        /// For callers that want the index exactly as it was before the audit existed.
        static let off = Policy(maxRecords: 0, maxBytes: 0, suspectMismatches: .max)
    }

    /// One cached record the audit may re-read: where it sits in the rotation and what re-reading it costs.
    struct Entry: Sendable, Equatable {
        var path: String
        var verifiedAt: Date?
        var bytes: Int64
    }

    /// Rotation order: the record read longest ago first, and among equals — every record a scan built carries
    /// that scan's stamp — by path, so the order is the same on every launch.
    static func ordered(_ entries: [Entry]) -> [Entry] {
        entries.sorted {
            let l = $0.verifiedAt ?? .distantPast, r = $1.verifiedAt ?? .distantPast
            return l != r ? l < r : $0.path < $1.path
        }
    }

    /// This scan's sample, in rotation order.
    ///
    /// A candidate that does not fit what is left of the byte budget is passed over rather than ending the
    /// sample, so one large transcript does not cost the scan the small ones behind it; it keeps its old stamp
    /// and so reaches the head of the rotation, where it is taken whatever it costs.
    static func select(_ entries: [Entry], policy: Policy) -> [Entry] {
        let queue = ordered(entries)
        return take(Array(queue.indices), bytes: queue.map(\.bytes), policy: policy).map { queue[$0] }
    }

    /// `select` over positions, so `period` can run it once per simulated scan without hashing a path.
    private static func take(_ order: [Int], bytes: [Int64], policy: Policy) -> [Int] {
        guard policy.maxRecords > 0 else { return [] }
        var out: [Int] = []
        var total: Int64 = 0
        for i in order {
            if out.count >= policy.maxRecords { break }
            guard out.isEmpty || total + bytes[i] <= policy.maxBytes else { continue }
            out.append(i)
            total += bytes[i]
        }
        return out
    }

    /// Scans until every entry has been re-read at least once under `policy`, if nothing changes meanwhile — the
    /// period the ledger reports. Simulated rather than estimated, because the byte budget makes the answer
    /// depend on the order: each scan's sample moves to the back of the rotation in path order, exactly as the
    /// stamps order it. nil when the policy reads nothing.
    ///
    /// Linear per simulated scan: 3,000 entries over a 100-scan rotation is 300,000 steps, which is why it can
    /// run at the end of every pass.
    static func period(_ entries: [Entry], policy: Policy) -> Int? {
        guard policy.maxRecords > 0 else { return nil }
        let sorted = ordered(entries)
        guard !sorted.isEmpty else { return 0 }
        let bytes = sorted.map(\.bytes)
        var pathRank = [Int](repeating: 0, count: sorted.count)
        for (rank, i) in sorted.indices.sorted(by: { sorted[$0].path < sorted[$1].path }).enumerated() { pathRank[i] = rank }
        var queue = Array(sorted.indices)
        var read = [Bool](repeating: false, count: sorted.count)
        var unread = sorted.count
        var scans = 0
        // Every scan takes at least the head, so `entries.count` scans always suffice.
        while unread > 0 && scans < sorted.count {
            scans += 1
            let taken = take(queue, bytes: bytes, policy: policy)
            var isTaken = [Bool](repeating: false, count: sorted.count)
            for i in taken {
                isTaken[i] = true
                if !read[i] { read[i] = true; unread -= 1 }
            }
            queue = queue.filter { !isTaken[$0] } + taken.sorted { pathRank[$0] < pathRank[$1] }
        }
        return scans
    }

    /// The rotation as the next scan will find it: every record in `index` that carries a reusable fingerprint.
    /// Database rows never do in the sense that matters — each is rebuilt from its store on every pass.
    static func entries(_ index: SessionIndex) -> [Entry] {
        index.sessions.compactMap { r in
            guard !r.transcriptPath.hasPrefix("db:"), let fp = index.fileFingerprints[r.transcriptPath] else { return nil }
            // Nor one the pass never offers the audit: an encrypted Antigravity conversation (`.pb`) is listed from its
            // index row, with nothing of its own to read again. Counted, it made the rotation longer than the records
            // it re-reads, and "every cached record within N scans" a claim about records no scan reads.
            guard !(r.agent == .antigravity && URL(fileURLWithPath: r.transcriptPath).pathExtension == "pb") else { return nil }
            let size = sourceBytes(fp)
            let bytes = r.agent == .codex ? codexCost(size, tailOnly: !r.transcriptFullyParsed, path: r.transcriptPath) : size
            return Entry(path: r.transcriptPath, verifiedAt: r.verifiedAt, bytes: bytes)
        }
    }

    /// What re-reading a Codex rollout costs the budget: the tail one read from its tail is read from again, and the whole
    /// file otherwise — and always for one Codex compressed, which has no tail to read without decoding all of it.
    static func codexCost(_ fileBytes: Int64, tailOnly: Bool, path: String) -> Int64 {
        tailOnly && !Zstd.isCompressed(URL(fileURLWithPath: path)) ? min(fileBytes, Int64(CodexSessions.tailBytes)) : fileBytes
    }

    /// The source's size, from the fingerprint the walk just took: "size:mtime" for a file, "size:mtime:state"
    /// for a Codex thread, "missing:…" for a rollout that was not on disk — which costs nothing to read again.
    static func sourceBytes(_ fingerprint: String) -> Int64 {
        Int64(fingerprint.prefix { $0 != ":" }) ?? 0
    }

    // MARK: Comparing like with like

    /// The groups of fields in which a cached record and a fresh read of its unchanged source disagree, or
    /// nothing when they agree.
    ///
    /// Every stored property is compared — `==` over the whole record decides — and the groups only name what
    /// moved: the ones every number on screen is built from (usage with cache reads and writes, cost, models,
    /// project, turns, timestamps, whether the source was read in full, the links that roll a spawned run into
    /// its session), and a last group for anything a field added later changes, so a new field is compared
    /// before anyone remembers to name it.
    ///
    /// What a pass derives rather than reads is left out: the roll-up of spawned runs (`childUsage`,
    /// `childCost`, `childCount`, `filesChangedInTree`), project association, and the stamp itself.
    static func differences(cached: SessionRecord, fresh: SessionRecord) -> [String] {
        let a = comparable(cached), b = comparable(fresh)
        guard a != b else { return [] }
        var out: [String] = []
        func group(_ name: String, _ differs: Bool) { if differs { out.append(name) } }
        group("usage", a.usage != b.usage || a.usageAvailability != b.usageAvailability
              || a.vendorUsage != b.vendorUsage || a.replayedTokens != b.replayedTokens)
        group("cost", a.costEstimate != b.costEstimate || a.vendorCostUSD != b.vendorCostUSD)
        group("models", a.models != b.models)
        group("project", a.projectPath != b.projectPath || a.worktreePath != b.worktreePath || a.gitBranch != b.gitBranch)
        group("turns", a.turns != b.turns || a.userMessages != b.userMessages)
        group("timestamps", a.startedAt != b.startedAt || a.endedAt != b.endedAt)
        group("read completeness", a.transcriptFullyParsed != b.transcriptFullyParsed)
        group("child links", a.sessionId != b.sessionId || a.parentSessionId != b.parentSessionId || a.isSubagent != b.isSubagent
              || a.agentType != b.agentType || a.spawnDepth != b.spawnDepth || a.workflowRunId != b.workflowRunId)
        group("context", a.firstTurnContextTokens != b.firstTurnContextTokens || a.lastContextTokens != b.lastContextTokens
              || a.contextWindow != b.contextWindow)
        group("tools", a.toolCalls != b.toolCalls || a.toolResultChars != b.toolResultChars || a.toolResultCount != b.toolResultCount
              || a.toolResultMaxChars != b.toolResultMaxChars || a.toolErrors != b.toolErrors || a.toolTimeouts != b.toolTimeouts
              || a.toolResultImages != b.toolResultImages || a.toolResultImageTokens != b.toolResultImageTokens
              || a.imagesWithoutDimensions != b.imagesWithoutDimensions || a.toolCalibration != b.toolCalibration
              || a.fileReads != b.fileReads || a.skillsInvoked != b.skillsInvoked || a.agentsSpawned != b.agentsSpawned
              || a.commandsInvoked != b.commandsInvoked || a.commandExecutions != b.commandExecutions)
        group("effort", a.effortByLevel != b.effortByLevel || a.effortIsThreadWide != b.effortIsThreadWide)
        group("file changes", a.fileEdits != b.fileEdits || a.fileEditsBeyondCap != b.fileEditsBeyondCap
              || a.fileEditsUnplaced != b.fileEditsUnplaced || a.unverifiedFileTools != b.unverifiedFileTools)
        group("labels", a.title != b.title || a.firstPrompt != b.firstPrompt || a.cliVersion != b.cliVersion
              || a.source != b.source || a.resumeCommand != b.resumeCommand)
        if out.isEmpty { out.append("other") }
        return out
    }

    /// The name a source that no longer yields any record at all is reported under.
    static let vanished = "record"

    private static func comparable(_ r: SessionRecord) -> SessionRecord {
        var r = r
        r.verifiedAt = nil
        // Association comes from a separate metadata read on every scan, not from the transcript parser.
        r.projectAssociation = nil
        // File search revisions are derived from the indexer's source fingerprint, not parsed content.
        if r.transcriptPath.hasPrefix("/") { r.searchRevision = nil }
        r.childUsage = TokenUsage(); r.childCost = nil; r.childCount = 0
        r.childUsageUnrecorded = 0; r.childUsagePartial = 0
        // Stamped by `rollUpChildren` on every record read for edits; a parse never sets it.
        r.filesChangedInTree = nil
        r.fileEditsIncompleteInTree = nil
        r.fileEditsUnread = nil
        return r
    }

    // MARK: What it says

    /// The phase-line clause for one scan, or nil when the scan re-read nothing.
    ///
    /// "24 re-verified" on an ordinary scan — the instrument is only worth anything if it visibly ran — and the
    /// agent, the count and the fields when something differed, because that is the one scan on which numbers
    /// changed with nothing on disk having moved.
    static func phaseClause(_ coverage: [AgentKind: SessionCoverage]) -> String? {
        let audited = coverage.compactMap { agent, cov in cov.audit.map { (agent, $0) } }.sorted { $0.0.rawValue < $1.0.rawValue }
        let checked = audited.reduce(0) { $0 + $1.1.checked }
        guard checked > 0 else { return nil }
        var s = "\(checked.formatted()) re-verified"
        for (agent, a) in audited where a.repaired > 0 {
            if a.rereadAll {
                s += " · \(agent.displayName)'s cache failed its audit, so all \(a.checked.formatted()) of its cached records were read again (\(a.repaired.formatted()) differed: \(Format.list(a.differed)))"
            } else {
                s += " · \(Format.count(a.repaired, "cached \(agent.displayName) record")) differed from \(a.repaired == 1 ? "its" : "their") unchanged source and \(a.repaired == 1 ? "was" : "were") rebuilt (\(Format.list(a.differed)))"
            }
        }
        return s
    }

    /// The coverage note for re-reads the source refused. Such a record is handled exactly as a failed read on
    /// the main path is: the last complete record is kept, its fingerprint is dropped, and the next scan reads
    /// the file again whether or not it has changed.
    static func unreadableNote(_ n: Int, agent: AgentKind) -> String {
        "\(Format.count(n, "cached \(agent.displayName) record")) could not be re-read by the cache audit, though \(n == 1 ? "its source's" : "their sources'") size and date had not changed. The last complete record was kept; totals may be stale until a rescan reads \(n == 1 ? "it" : "them") again."
    }

    /// The diagnostic report's line: this scan, the ledger since this build first indexed, and the rotation.
    static func reportLine(coverage: [AgentKind: SessionCoverage], ledger: SessionAuditLedger) -> String? {
        guard ledger.scans > 0 || ledger.candidates > 0 else { return nil }
        let thisScan = coverage.values.compactMap(\.audit)
        let checked = thisScan.reduce(0) { $0 + $1.checked }, repaired = thisScan.reduce(0) { $0 + $1.repaired }
        var parts = ["\(checked.formatted()) re-verified last scan, \(repaired == 0 ? "none" : repaired.formatted()) differed"]
        parts.append("\(ledger.checked.formatted()) over \(Format.count(ledger.scans, "scan")) since this build first indexed, \(ledger.repaired == 0 ? "none" : ledger.repaired.formatted()) differed"
                     + (ledger.rereadAll > 0 ? ", \(Format.count(ledger.rereadAll, "agent-wide re-read"))" : ""))
        if let when = ledger.lastRepairAt, let what = ledger.lastRepair {
            parts.append("last difference \(when.formatted(.iso8601.year().month().day())) (\(what))")
        }
        if let period = ledger.periodScans {
            parts.append("every one of \(ledger.candidates.formatted()) cached records re-read within \(Format.count(period, "scan"))")
        }
        return parts.joined(separator: " · ")
    }
}

/// What one scan's audit did for one agent. Written only by builds that have every field, so the synthesized
/// decoder is safe; a field added later must be optional or decoded with a default, or a cache that carries
/// this struct would be refused as unreadable instead of as another build's.
struct SessionAuditCoverage: Codable, Hashable, Sendable {
    /// Cached records re-read and compared.
    var checked = 0
    /// Of those, records whose unchanged source no longer produced them: replaced with what it produces now, or
    /// removed where it produces nothing.
    var repaired = 0
    /// Re-reads the source refused. See `SessionAudit.unreadableNote`.
    var unreadable = 0
    /// The groups of fields that differed, sorted. See `SessionAudit.differences`.
    var differed: [String] = []
    /// The sample differed `Policy.suspectMismatches` times or more, so every cached record of this agent was
    /// read again on this scan.
    var rereadAll = false
}

/// The audit's record since the index was first built, so a report sent days after a repair still carries it.
/// Every counter is cumulative except the last three, which describe the latest scan's rotation.
struct SessionAuditLedger: Codable, Hashable, Sendable {
    /// Scans that re-read at least one cached record.
    var scans = 0
    var checked = 0
    var repaired = 0
    /// Scans on which one agent's whole cache was read again.
    var rereadAll = 0
    var lastRepairAt: Date?
    /// "Claude Code: usage, cost" — agents and field groups, never a path.
    var lastRepair: String?
    /// Cached records the latest scan could have re-read.
    var candidates = 0
    /// Scans the policy needs to re-read every one of them once. See `SessionAudit.period`.
    var periodScans: Int?
    /// The oldest verification among them after the latest scan.
    var oldestVerified: Date?

    init() {}

    /// Tolerant of every key, like `SessionIndex` itself: this is header data, and a header that fails to decode
    /// costs a full re-index for a reason that has nothing to do with the records.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scans = try c.decodeIfPresent(Int.self, forKey: .scans) ?? 0
        checked = try c.decodeIfPresent(Int.self, forKey: .checked) ?? 0
        repaired = try c.decodeIfPresent(Int.self, forKey: .repaired) ?? 0
        rereadAll = try c.decodeIfPresent(Int.self, forKey: .rereadAll) ?? 0
        lastRepairAt = try c.decodeIfPresent(Date.self, forKey: .lastRepairAt)
        lastRepair = try c.decodeIfPresent(String.self, forKey: .lastRepair)
        candidates = try c.decodeIfPresent(Int.self, forKey: .candidates) ?? 0
        periodScans = try c.decodeIfPresent(Int.self, forKey: .periodScans)
        oldestVerified = try c.decodeIfPresent(Date.self, forKey: .oldestVerified)
    }

    /// Folds one scan's per-agent results in.
    mutating func record(_ scan: [AgentKind: SessionAuditCoverage], at date: Date) {
        let checkedNow = scan.values.reduce(0) { $0 + $1.checked }
        guard checkedNow > 0 else { return }
        scans += 1
        checked += checkedNow
        let differing = scan.filter { $0.value.repaired > 0 }.sorted { $0.key.rawValue < $1.key.rawValue }
        repaired += differing.reduce(0) { $0 + $1.value.repaired }
        rereadAll += scan.values.filter(\.rereadAll).count
        if !differing.isEmpty {
            lastRepairAt = date
            lastRepair = differing.map { "\($0.key.displayName): \($0.value.differed.joined(separator: ", "))" }.joined(separator: "; ")
        }
    }
}
