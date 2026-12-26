import Foundation

/// A session's models, most used first — and, where two were used the same number of times, by name.
///
/// The tally is a `Dictionary`, whose iteration order is seeded per process, and `sorted(by:)` leaves the
/// elements its comparator calls equal in whatever order it was handed them. Ranking by count alone therefore
/// chose between two equally-used models differently on different launches, and the choice is not cosmetic:
/// the first of this list is `SessionRecord.primaryModel`, the name the Claude reader's 1M-window test reads, and
/// the model the live-runtime row shows. A session that used two models once each — the ordinary shape of one that
/// switched part-way — changed its cost estimate and its context window between launches with nothing on disk having
/// moved.
enum ModelRanking {
    static func ranked(_ counts: [String: Int]) -> [String] {
        counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
    }
}

/// Builds and maintains a local index of agent sessions. Transcripts are parsed incrementally: a file is
/// re-read only when its size or modification time changed since the last index.
actor SessionIndexer {
    // v10: each session says whether Herdway read its transcript in full and whether its level is one
    // thread-wide setting rather than a per-turn tally, so a Codex thread Herdway never read is not counted as
    // one Codex recorded nothing for. v9 added the level itself (`effortByLevel`), from Claude Code's
    // per-record `effort`, Codex's per-turn `turn_context` and `threads.reasoning_effort`. v8 counted text
    // results per result as well as per character and carried each session's own chars-per-token pairs
    // (`ToolCalibrationSample`); v7 attributed tool output by the content the model received, with images
    // counted by pixel dimensions; v6 added sub-agent and workflow transcripts. A bump re-reads every
    // transcript, which is the point: the cache is keyed by file fingerprint, so an unchanged file would
    // otherwise keep its old numbers and no amount of new arithmetic downstream would touch them.
    // Resolved on use, not at init: the test host constructs AppModel — and therefore this actor — before the
    // test bundle installs FS.applicationSupportOverride, so a stored URL would bind to the user's real folder
    // and the first index would rewrite (and prune) the caches the suite is supposed to leave alone.
    // v11 (2026-09-06 evening sweep): Codex MCP calls read from `namespace`, the replay baseline no longer ends on
    // a rate-limit-only counter, human turns disqualify a calibration pair, Gemini `info` records are not turns.
    // v12 (2026-09-07 sweep): an OpenCode session's `parent_id` is carried as `parentSessionId`, so its runs
    // roll up like every other agent's instead of standing alone.
    // v13 (T3): each Claude record carries the files its Reads returned (`fileReads`). The bump is not about
    // decoding — `fileReads` has a default, so a v12 cache decodes cleanly. It is about the fingerprint: every
    // unchanged transcript would be restored with an empty map, no pass would look at it again, and the
    // largest-inputs table's window scope and the re-read finding would be silently empty for all 3,359
    // records on this Mac. The cost is one full re-index of 1.3 GB of Claude transcripts and the Codex
    // rollouts inside the 60 MB / 14-day caps.
    // v15 (2026-09-15 sweep): a spawned Codex thread's replay prefix also ends at its first inter-agent record,
    // `tokens_used` no longer stands in for a counter that was read, and a Codex counter that started again is
    // charged every segment rather than its last. Most affected rollouts are weeks old and will never change
    // again, so without the bump their records — 14.0 billion phantom input tokens here — would be restored
    // from the cache by fingerprint forever.
    // v16: JSONL tails keep the first record when the byte limit falls exactly on a line boundary. Re-read
    // unchanged rollouts too, so a counter omitted by the old reader is not kept indefinitely by fingerprint.
    // v17 (2026-09-19): a calibration pair needs the previous request's final record, and neither Claude Code's
    // bookkeeping nor a `total_tokens_reminder` disqualifies one. Every Claude record carries its own pairs, so
    // without the bump the unchanged transcripts would keep the ones the old rule counted — sub-agent pairs
    // only, Bash at 1.81 characters per token — for as long as they stay on disk.
    // v18 (2026-09-20, round 9): the bump this round exists to argue for. A Codex thread now keeps the project,
    // model, CLI version and thread source its own database holds whenever that database can be read — and the
    // records already on disk were written by a reader that could not tell a database that refused from one
    // with nothing in it. On this Mac 1,554 of 1,686 of them had no project and none had a model, which is
    // $1,980 of Codex spend against the $16,255 the same files hold; every one would have been restored by
    // fingerprint and kept for as long as its rollout went unchanged. `SessionCoverage` also gained
    // `storeUnreadable`, which a synthesized `Codable` cannot supply from its default, so a v17 file would be
    // refused anyway — the point of the bump is that the refusal is a decision here and not an accident of a
    // field. Cost: one full re-index, 20.0 s against 4.7 s on this Mac, once.
    // v19 does not exist and should not. From round 12 the cache carries `builtBy`, the running binary's own
    // code directory hash, and `adoptableCache` refuses a file another build wrote — so a reader change
    // invalidates the records it would otherwise have poisoned without anyone having to notice that it did.
    // The name above is now only about the *shape* of the file: bump it when a cache this build could not
    // decode would otherwise be read, not when a reader changes. Every entry above this line is a reader
    // change, and each one needed a human to make the connection.
    static let cacheFileName = "sessions-v19.json"
    private var cacheURL: URL { (cacheDirectory ?? FS.cachesDirectory).appending(path: Self.cacheFileName) }
    /// Nil for the app, which resolves `FS.cachesDirectory` on use for the reason above. A test hands one of
    /// its own, so a cache it plants cannot be overwritten by another suite's index pass mid-test.
    private let cacheDirectory: URL?
    /// Fixture roots let recovery tests exercise real directory walks without changing the user's store.
    private let claudeProjectsRoot: URL?
    private let codexHome: URL?
    private let antigravityRoots: [URL]?
    private let openCodeDatabase: URL?
    private let copilotDatabase: URL?
    private let cursorUserDirectory: URL?
    /// How often `refreshWorkNotes` persists the full multi-megabyte session cache to disk while the app
    /// is running. In-memory state (`acceptedIndex`) still updates immediately on every turn end, and any
    /// deferred changes flush on orderly exit or the next full scan.
    static let defaultWorkNoteCacheWriteInterval: TimeInterval = 600
    /// How much of the cache each pass re-reads to check it. See `SessionAudit`.
    private let auditPolicy: SessionAudit.Policy
    private let workNoteCacheWriteInterval: TimeInterval
    init(cacheDirectory: URL? = nil, claudeProjectsRoot: URL? = nil, codexHome: URL? = nil, antigravityRoots: [URL]? = nil,
         openCodeDatabase: URL? = nil, copilotDatabase: URL? = nil, cursorUserDirectory: URL? = nil,
         audit: SessionAudit.Policy = .standard,
         workNoteCacheWriteInterval: TimeInterval = defaultWorkNoteCacheWriteInterval) {
        self.cacheDirectory = cacheDirectory
        self.claudeProjectsRoot = claudeProjectsRoot
        self.codexHome = codexHome
        self.antigravityRoots = antigravityRoots
        self.openCodeDatabase = openCodeDatabase
        self.copilotDatabase = copilotDatabase
        self.cursorUserDirectory = cursorUserDirectory
        self.auditPolicy = audit
        self.workNoteCacheWriteInterval = workNoteCacheWriteInterval
    }
    private static let staleCacheNames = ["sessions-v3.json", "sessions-v4.json", "sessions-v5.json", "sessions-v6.json", "sessions-v7.json", "sessions-v8.json", "sessions-v9.json", "sessions-v10.json", "sessions-v11.json", "sessions-v12.json", "sessions-v13.json", "sessions-v14.json", "sessions-v15.json", "sessions-v16.json", "sessions-v17.json", "sessions-v18.json"]
    private var loadedFromDisk = false
    private var acceptedIndex: SessionIndex?
    private var revision: UInt64 = 0
    private var lastCacheWriteAt: Date?
    private let pendingFlush = PendingCacheFlush()
    private var mutationBusy = false
    private var mutationWaiters: [CheckedContinuation<Void, Never>] = []

    /// Holds deferred `refreshWorkNotes` snapshots so `NSApplication.willTerminateNotification` can flush
    /// synchronously on exit without blocking on actor hops.
    private final class PendingCacheFlush: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: (index: SessionIndex, url: URL)?
        func set(_ index: SessionIndex, url: URL) {
            lock.lock(); pending = (index, url); lock.unlock()
        }
        func clear() {
            lock.lock(); pending = nil; lock.unlock()
        }
        func take() -> (index: SessionIndex, url: URL)? {
            lock.lock(); defer { lock.unlock() }
            let current = pending
            pending = nil
            return current
        }
        var hasPending: Bool {
            lock.lock(); defer { lock.unlock() }
            return pending != nil
        }
    }

    /// Persists any deferred work-note session updates synchronously on orderly exit.
    nonisolated func flushPendingCacheSynchronously() {
        guard let (index, url) = pendingFlush.take(), let bytes = Self.encodeCache(index) else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url, options: [.atomic])
        } catch {}
    }

    /// Actor reentrancy must not let a scan suspended at a task group overwrite a selected full read.
    /// The gate belongs to this background actor; no main-actor lock is held during IO.
    private func beginMutation() async {
        if mutationBusy { await withCheckedContinuation { mutationWaiters.append($0) } }
        else { mutationBusy = true }
    }

    private func endMutation() {
        if mutationWaiters.isEmpty { mutationBusy = false }
        else { mutationWaiters.removeFirst().resume() }
    }
    /// Why the last `loadCache` found a file it could not use; nil when it used one or there was none.
    private(set) var lastCacheRefusal: CacheRefusal?

    /// What one index pass did, so the phase line can say it.
    ///
    /// "3,392 records" said nothing about where they came from: on this Mac all but a handful are restored from
    /// the cache by fingerprint, and the few seconds the phase costs are spent on the files that changed.
    struct Pass: Sendable {
        var index = SessionIndex()
        var revision: UInt64 = 0
        var refreshedWorkNoteIDs: Set<String> = []
        var retryWorkNoteSources: [WorkNoteSource] = []
        /// Transcripts whose fingerprint changed, so they were parsed again on this pass.
        var reindexed = 0
        /// Transcripts restored from the cache untouched.
        var reused = 0
        /// Why the cache on disk was not used, when there was one to refuse.
        var refusedCache: CacheRefusal?
        /// Sources of restored records this pass read again to check them, in the order it read them: the
        /// rotation's sample, then any agent-wide re-read. See `SessionAudit`.
        var auditedPaths: [String] = []

        var detail: String {
            var s = "session cache: \(reused.formatted()) loaded · \(reindexed.formatted()) re-indexed · \(index.sessions.count.formatted()) records"
            if let audit = SessionAudit.phaseClause(index.coverage) { s += " · \(audit)" }
            // A scan that reads every transcript again takes four times as long as one that reads none of
            // them (20.0 s against 4.7 s on this Mac), and "0 loaded" is the symptom, not the reason. Said
            // here, so the one slow scan after an upgrade reads as the deliberate act it is rather than as
            // something going wrong.
            if let refusedCache { s += " · \(refusedCache.detail)" }
            let readErrors = index.coverage.values.reduce(0) { $0 + $1.errors }
            if readErrors > 0 {
                s += " · \(Format.count(readErrors, "session record")) could not be fully indexed"
            }
            // Named on the phase line itself, not only inside the section, because this is the one thing about
            // a scan that changes what every number downstream of it means — and the phase line is what the
            // ready file, the launch check and Settings ▸ Diagnostics all read.
            let unreadable = index.coverage.filter { $0.value.storeUnreadable }.keys.sorted { $0.rawValue < $1.rawValue }
            if !unreadable.isEmpty {
                s += " · \(Format.list(unreadable.map(\.displayName)))'s own index could not be read"
            }
            let mismatched = index.coverage.filter { $0.value.storeWindowMismatch == true }.keys.sorted { $0.rawValue < $1.rawValue }
            if !mismatched.isEmpty {
                s += " · \(Format.list(mismatched.map(\.displayName)))'s database and rollout dates disagree"
            }
            let incomplete = index.coverage.filter { $0.value.sourceListingIncomplete == true }.keys.sorted { $0.rawValue < $1.rawValue }
            if !incomplete.isEmpty {
                s += " · \(Format.list(incomplete.map(\.displayName))) transcript folders could not all be listed"
            }
            let unreadableFiles = index.coverage.filter { $0.value.sourceReadIncomplete == true }.keys.sorted { $0.rawValue < $1.rawValue }
            if !unreadableFiles.isEmpty {
                s += " · \(Format.list(unreadableFiles.map(\.displayName))) transcript files could not all be read"
            }
            return s
        }
    }

    /// The cached index, with nothing read from any agent's store.
    ///
    /// Split out of `index` so the window can draw the numbers it already has before the scan starts. The
    /// 6.7 MB cache on this Mac decodes in well under a second, and every tile, the badge and the daily chart
    /// are functions of it — they used to sit blank for four seconds while an inventory scan ran first.
    func loadCache() -> SessionIndex? {
        guard !loadedFromDisk else { return nil }
        pruneStaleCaches()
        let classified = Self.classifyCache(FS.readData(cacheURL))
        lastCacheRefusal = classified.refusal
        guard let cached = classified.index else { return nil }
        // Only a cache that actually decoded counts as read. Setting the flag on the failing path would tell
        // `pass` that the disk had already been consulted, and a cache written by an older record shape —
        // exactly the case this guard is for — would never be retried within the same launch.
        loadedFromDisk = true
        acceptedIndex = cached
        lastCacheWriteAt = FS.modificationDate(cacheURL) ?? Date()
        return cached
    }

    /// The cached index, if it may be used at all. The one rule both readers of the file apply.
    ///
    /// Priced with an older table, it may not: every cached cost is a number the current table would not
    /// produce, and only the transcripts that happened to change would be re-priced. `loadCache` refused such
    /// a file and `pass` then decoded the same file with no check, reused every unchanged record's cost, and
    /// stamped the current version on the result — so a price change reached no transcript that had not
    /// changed, and the stamp made that permanent. Round 7's re-price only happened because the same change
    /// also renamed the file.
    /// Written by another build, it may not either — and that is the rule this file's version history is made
    /// of. A record is reused whenever its transcript's size and mtime are unchanged, and neither says
    /// anything about the reader that produced it, so every reader change since v13 has had to be paired with
    /// a rename of the file above or the old numbers would be restored by fingerprint for as long as the
    /// transcripts sat still: 14.0 billion phantom input tokens (v15), Bash calibrated at 1.81 characters per
    /// token (v17), $1,980 of Codex spend against the $16,255 the same files hold (v18). Each was caught by
    /// somebody remembering. The v18 comment says its own bump "was very nearly an accident rather than a
    /// decision", which is the honest description of a defence made of human memory.
    ///
    /// `builtBy` retires that duty. The stamp is the running binary's code directory hash, so it changes with
    /// every build whose bytes differ — including one where the reader changed and nobody thought about the
    /// cache. The cost is one full re-index on the first launch of a new build (20.0 s against 4.7 s on this
    /// Mac) and it buys the one guarantee the fingerprint cannot give: every number on screen was produced by
    /// the code that is running. Nothing is lost by re-indexing — the index only ever holds records for files
    /// that are still on disk and inside the window, and the quota history is a file of its own.
    static func adoptableCache(_ data: Data?) -> SessionIndex? { classifyCache(data).index }

    /// Why a cache that exists was not used. Every case costs a full re-index, so every case is worth naming.
    enum CacheRefusal: Error, Sendable, Equatable {
        case unreadable, otherBuild, priceTable

        var detail: String {
            switch self {
            case .unreadable: "the cache on disk could not be read, so every record was built again"
            case .otherBuild: "written by a different build of Herdway, so every record was read again by this one's readers"
            case .priceTable: "priced with an older table, so every record was read and priced again"
            }
        }
    }

    /// The cache and, when it was refused, why. One decode, so the reason cannot disagree with the verdict.
    static func classifyCache(_ data: Data?) -> (index: SessionIndex?, refusal: CacheRefusal?) {
        guard let data else { return (nil, nil) }
        // Check provenance in the same decoder before materializing thousands of SessionRecords.
        // An upgrade used to allocate the entire obsolete index only to throw it away, then do it
        // again when the launch scan checked the cache. JSON syntax is still validated by the decoder.
        struct Adoptable: Decodable {
            let index: SessionIndex
            enum Keys: String, CodingKey { case builtBy }
            init(from decoder: Decoder) throws {
                let header = try decoder.container(keyedBy: Keys.self)
                guard try header.decodeIfPresent(String.self, forKey: .builtBy) ?? "" == CodeIdentity.buildFingerprint else {
                    throw CacheRefusal.otherBuild
                }
                index = try SessionIndex(from: decoder)
                // A malformed cache claiming this build is unreadable, even if it also has an
                // old or absent price stamp. Preserve that diagnostic after validating its records.
                guard index.priceTableVersion == Pricing.tableVersion else { throw CacheRefusal.priceTable }
            }
        }
        do { return (try JSONDecoder().decode(Adoptable.self, from: data).index, nil) }
        catch let refusal as CacheRefusal { return (nil, refusal) }
        catch { return (nil, .unreadable) }
    }

    private func pruneStaleCaches() {
        // Superseded caches are dead weight (≈5 MB each) and nothing reads them again.
        for name in Self.staleCacheNames {
            let old = cacheURL.deletingLastPathComponent().appending(path: name)
            if FS.exists(old) { try? FileManager.default.removeItem(at: old) }
        }
    }

    func index(previous: SessionIndex, historyDays: Int, progress: @Sendable (String) -> Void) async -> SessionIndex {
        await pass(previous: previous, historyDays: historyDays, progress: progress).index
    }

    /// Reads only the selected saved session. The parser runs detached; cancellation is propagated to it
    /// and checked between bounded chunks/records. Nothing is merged or cached on a failed attempt.
    func loadDetails(for selected: SessionRecord, previous: SessionIndex,
                     progress: @escaping @Sendable (SessionDetailRead.Progress) -> Void) async -> SessionDetailRead.Result {
        await beginMutation()
        defer { endMutation() }
        if Task.isCancelled { return .cancelled }
        let base = acceptedIndex ?? previous
        guard base.builtBy == CodeIdentity.buildFingerprint, base.priceTableVersion == Pricing.tableVersion,
              selected.agent == .codex, let current = base.record(id: selected.id),
              current.transcriptPath == selected.transcriptPath else { return .failed(.notAvailable) }
        let home = codexHome ?? AgentKind.codex.homeDirectory
        let worker = Task.detached(priority: .userInitiated) { () -> (SessionRecord?, SessionDetailRead.Source?, SessionDetailRead.Failure?) in
            guard !Task.isCancelled else { return (nil, nil, nil) }
            guard let thread = autoreleasepool(invoking: { CodexSessions.threads(cutoff: .distantPast, home: home, ids: [current.sessionId]).threads.first(where: { $0.id == current.sessionId }) }),
                  thread.rolloutPath == current.transcriptPath,
                  let source = SessionDetailRead.Source(thread: thread) else { return (nil, nil, .notAvailable) }
            let throttler = DetailReadProgress(progress, total: source.length)
            let bounded = JSONL.ReadControl(length: source.length, progress: { throttler.update($0) })
            let built = CodexSessions.indexed(thread, readInFull: true, detailControl: bounded)
            if Task.isCancelled { return (nil, nil, nil) }
            guard let refreshed = autoreleasepool(invoking: { CodexSessions.threads(cutoff: .distantPast, home: home, ids: [thread.id]).threads.first(where: { $0.id == thread.id }) }),
                  let restamped = SessionDetailRead.Source(thread: refreshed), restamped == source else { return (nil, nil, .sourceChanged) }
            if let failure = built.detailFailure { return (nil, nil, failure) }
            guard !built.readFailed, let record = built.record, record.transcriptFullyParsed else { return (nil, nil, .unreadable) }
            return (record, source, nil)
        }
        let (record, source, failure) = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        if Task.isCancelled { return .cancelled }
        if let failure { return .failed(failure) }
        guard var record, let source else { return .cancelled }
        let readAt = Date()
        record.verifiedAt = readAt
        record.detailsReadAt = readAt
        record.projectAssociation = current.projectAssociation
        let fingerprint = "\(source.length):\(source.modified.timeIntervalSince1970):\(Self.stableHash(source.row))"
        record.searchRevision = "\(record.transcriptPath)|\(fingerprint)"
        var enriched = base
        enriched.sessions = Self.rollUpChildren(base.sessions.map { $0.id == record.id ? record : $0 })
            .sorted { ($0.endedAt ?? $0.startedAt ?? .distantPast) > ($1.endedAt ?? $1.startedAt ?? .distantPast) }
        // Never stamp old parsed facts with a newly observed file generation. Even an external write in
        // the final check/write interval must leave the cache keyed to the bytes this operation captured.
        enriched.fileFingerprints[record.transcriptPath] = fingerprint
        for (agent, rollup) in Self.coverageRollup(enriched.sessions) {
            var cov = enriched.coverage[agent] ?? SessionCoverage()
            cov.filesIndexed = rollup.top; cov.childFilesIndexed = rollup.children
            cov.childFilesSeen = max(cov.childFilesSeen, rollup.children)
            cov.recordsPartiallyRead = rollup.partial; cov.oldest = rollup.oldest; cov.newest = rollup.newest
            enriched.coverage[agent] = cov
        }
        enriched.toolCalibration = ToolTokenCalibration.build(from: enriched.sessions)
        enriched.priceTableVersion = Pricing.tableVersion
        enriched.builtBy = CodeIdentity.buildFingerprint
        guard let bytes = Self.encodeCache(enriched) else { return .failed(.cacheWrite) }
        if Task.isCancelled { return .cancelled }
        // External writers are not serialized by this actor: check again after rollups and encoding.
        guard let t = autoreleasepool(invoking: { CodexSessions.threads(cutoff: .distantPast, home: home, ids: [current.sessionId]).threads.first(where: { $0.id == current.sessionId }) }),
              SessionDetailRead.Source(thread: t) == source else { return .failed(.sourceChanged) }
        if Task.isCancelled { return .cancelled }
        do {
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: cacheURL, options: [.atomic])
        } catch { return .failed(.cacheWrite) }
        lastCacheWriteAt = readAt
        pendingFlush.clear()
        revision += 1
        acceptedIndex = enriched
        return .loaded(index: enriched, revision: revision, readAt: readAt)
    }

    struct WorkNoteSource: Sendable {
        var agent: AgentKind
        var sessionID: String
        var path: String
        var observedAt = Date()
        var modifiedAt: Date? = nil
        var codexThread: CodexSessions.Thread? = nil
        var antigravitySummary: AntigravitySummary? = nil
        var id: String { agent.rawValue + "|" + sessionID }
    }

    /// Collapse duplicate processes before detecting a finished turn: an idle copy cannot settle
    /// another process still working in the same session. A disappearing process counts as an end.
    static func endedWorkNoteSources(previous: [LiveSession], current: [LiveSession]) -> [WorkNoteSource] {
        func busy(_ item: LiveSession) -> Bool {
            switch item.state { case .working, .waiting: true; default: false }
        }
        let active = Set(current.filter(busy).map { $0.agent.rawValue + "|" + $0.sessionId })
        var ended: [String: WorkNoteSource] = [:]
        for item in previous where busy(item) {
            let id = item.agent.rawValue + "|" + item.sessionId
            guard !active.contains(id), [.claude, .codex, .antigravity].contains(item.agent),
                  let path = item.transcriptPath, path.hasPrefix("/") else { continue }
            ended[id] = WorkNoteSource(agent: item.agent, sessionID: item.sessionId, path: path)
        }
        return ended.values.sorted { $0.id < $1.id }
    }

    /// Recent metadata only, on the existing two-minute poll. Claude's walk stops at top-level
    /// transcripts and a fixed entry budget; unchanged transcripts are never opened.
    static func recentWorkNoteSources(claude: URL, codex: URL, antigravity: [URL], since cutoff: Date, now: Date) -> [WorkNoteSource] {
        var result: [String: WorkNoteSource] = [:]
        if let walk = FS.deepEnumerator(of: claude, keys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey],
                                       options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            var recent: [WorkNoteSource] = []
            var visited = 0
            for case let file as URL in walk {
                visited += 1
                // Every entry to the second level counts, project folders and session folders too: 6,814 here (2026-12-13)
                // for 180 transcripts, after 3,196 project folders were made in a month. At 8,192 a burst like that ended
                // the walk before folders it had not reached, recent or not. Metadata only: a scandir of this tree took 59 ms.
                guard visited <= 65_536, !Task.isCancelled else { break }
                let values = try? file.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey])
                if values?.isDirectory == true {
                    if walk.level >= 2 { walk.skipDescendants() }
                    continue
                }
                guard walk.level == 2, file.pathExtension == "jsonl", values?.isRegularFile == true,
                      let modified = values?.contentModificationDate, modified >= cutoff else { continue }
                // Keep the caller's path spelling, including /var versus /private/var.
                let path = claude.appending(path: FS.relativePath(of: file, from: claude)).path
                recent.append(.init(agent: .claude, sessionID: file.deletingPathExtension().lastPathComponent,
                                    path: path, modifiedAt: modified))
            }
            for source in newestWorkNoteSources(recent, limit: 32) { result[source.id] = source }
        }
        for thread in CodexSessions.threads(cutoff: cutoff, home: codex, limit: 32, allowFallback: false).threads {
            let source = WorkNoteSource(agent: .codex, sessionID: thread.id, path: thread.rolloutPath,
                                        modifiedAt: thread.updatedAt, codexThread: thread)
            result[source.id] = source
        }
        for file in QuotaReader.recentRollouts(home: codex, now: now, limit: 32) where (FS.modificationDate(file) ?? .distantPast) >= cutoff {
            let name = file.lastPathComponent
            let compressed = name.hasSuffix(".jsonl.zst")
            guard compressed || file.pathExtension == "jsonl" else { continue }
            let id = String(name.dropLast(compressed ? 10 : 6).suffix(36))
            guard UUID(uuidString: id) != nil else { continue }
            let source = WorkNoteSource(agent: .codex, sessionID: id, path: file.path, modifiedAt: FS.modificationDate(file))
            if result[source.id] == nil { result[source.id] = source }
        }
        for root in antigravity {
            guard case .success(let rows) = AntigravitySummaries.read(root.appending(path: "conversation_summaries.db"), limit: 32) else { continue }
            for row in rows where (row.lastModified ?? .distantPast) >= cutoff {
                guard !row.id.isEmpty, !row.id.contains("/"), row.id != ".", row.id != ".." else { continue }
                let file = root.appending(path: "conversations/\(row.id).db")
                guard FS.exists(file) else { continue }
                let source = WorkNoteSource(agent: .antigravity, sessionID: row.id, path: file.path,
                                            modifiedAt: row.lastModified, antigravitySummary: row)
                if result[source.id] == nil { result[source.id] = source }
            }
        }
        return newestWorkNoteSources(Array(result.values), limit: 64)
    }

    static func newestWorkNoteSources(_ sources: [WorkNoteSource], limit: Int) -> [WorkNoteSource] {
        Array(sources.sorted {
            let left = $0.modifiedAt ?? .distantPast, right = $1.modifiedAt ?? .distantPast
            return left == right ? $0.id < $1.id : left > right
        }.prefix(limit))
    }

    /// Reparse only changed sources and atomically merge with the actor's newest accepted index.
    /// Unlike a scan, this never prunes unrelated rows or claims whole-store coverage was refreshed.
    func refreshWorkNotes(_ requested: [WorkNoteSource], previous: SessionIndex, includeRecent: Bool = false,
                          now: Date = Date(), retrying: Set<String> = []) async -> Pass? {
        await beginMutation()
        defer { endMutation() }
        guard !Task.isCancelled else { return nil }
        let base = acceptedIndex ?? previous
        let claude = claudeProjectsRoot ?? AgentKind.claude.homeDirectory.appending(path: "projects")
        let codex = codexHome ?? AgentKind.codex.homeDirectory
        let antigravity = antigravityRoots ?? AgentKind.antigravity.dataDirectories
        let since = max(now.addingTimeInterval(-72 * 3600), min(now.addingTimeInterval(-180), base.indexedAt ?? now))
        let worker = Task.detached(priority: .utility) { () -> (updated: [(SessionRecord, String)], verified: Set<String>, retry: [WorkNoteSource], associations: CodexProjectAssociations?) in
            var sources = Dictionary(requested.prefix(64).map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
            if includeRecent {
                for source in Self.recentWorkNoteSources(claude: claude, codex: codex, antigravity: antigravity, since: since, now: now) where sources.count < 64 {
                    if sources[source.id] == nil { sources[source.id] = source }
                }
            }
            let requestedIDs = Set(requested.map(\.id))
            var updated: [(SessionRecord, String)] = []
            var codexThreads: [CodexSessions.Thread] = []
            var verified = Set<String>()
            func unchanged(_ source: WorkNoteSource, old: SessionRecord?) {
                guard old == nil || old?.transcriptPath == source.path else { return }
                // A live end can precede the host's final disk/WAL flush. Discovery is already
                // settled, but an explicit end gets one delayed check before releasing its old note.
                if !requestedIDs.contains(source.id) || retrying.contains(source.id) { verified.insert(source.id) }
            }
            for var source in sources.values.sorted(by: { $0.id < $1.id }) {
                guard !Task.isCancelled else { return ([], [], [], nil) }
                guard source.path.hasPrefix("/") else { continue }
                var file = URL(fileURLWithPath: source.path)
                if !FS.exists(file) {
                    // Codex can archive or compress a rollout between the live observation and this read.
                    guard source.agent == .codex else { continue }
                    let plain = Zstd.isCompressed(file) ? file.deletingPathExtension().path : source.path
                    source.path = CodexSessions.rolloutFile(plain, home: codex)
                    file = URL(fileURLWithPath: source.path)
                    guard FS.exists(file) else { continue }
                    source.codexThread = nil
                }
                let old = base.record(id: source.id)
                var fingerprint: String
                var parsed: SessionRecord?
                switch source.agent {
                case .claude:
                    fingerprint = Self.fingerprint(file)
                    if base.fileFingerprints[source.path] == fingerprint {
                        unchanged(source, old: old)
                        continue
                    }
                    let claudeModel = self.claudeProjectsRoot == nil ? ClaudeConfig().model : nil
                    let read = ClaudeTranscripts.parseWithReadStatus(file, settingsModel: claudeModel)
                    guard !read.readFailed, Self.fingerprint(file) == fingerprint else { continue }
                    parsed = read.record
                case .codex:
                    let found = source.codexThread ?? CodexSessions.threads(cutoff: .distantPast, home: codex, ids: [source.sessionID], allowFallback: false).threads.first
                    let modified = FS.modificationDate(file) ?? now
                    let thread = found ?? CodexSessions.Thread(id: source.sessionID, rolloutPath: source.path,
                        createdAt: old?.startedAt ?? modified, updatedAt: modified, cwd: old?.projectPath ?? "",
                        title: old?.title ?? "", tokensUsed: 0, model: old?.primaryModel, gitBranch: old?.gitBranch,
                        cliVersion: old?.cliVersion, firstUserMessage: "", archived: false, isSubagent: false, source: "cli")
                    guard thread.rolloutPath == source.path else { continue }
                    let stamp = Self.fingerprint(file)
                    fingerprint = stamp + ":" + (found.map { Self.stableHash($0.stateFingerprint) } ?? "rollout-only")
                    if base.fileFingerprints[source.path] == fingerprint {
                        unchanged(source, old: old)
                        continue
                    }
                    let read = CodexSessions.indexed(thread)
                    guard !read.readFailed, Self.fingerprint(file) == stamp else { continue }
                    if let found {
                        guard CodexSessions.threads(cutoff: .distantPast, home: codex, ids: [source.sessionID], allowFallback: false)
                            .threads.first?.stateFingerprint == found.stateFingerprint else { continue }
                    }
                    parsed = read.record
                    if parsed != nil { codexThreads.append(thread) }
                case .antigravity:
                    let root = file.deletingLastPathComponent().deletingLastPathComponent()
                    let summaryDB = root.appending(path: "conversation_summaries.db")
                    let summary = source.antigravitySummary ?? (try? AntigravitySummaries.read(summaryDB, sessionIDs: [source.sessionID]).get().first)
                    let item = AntigravityConversations.Source(file: file, product: root.lastPathComponent, summary: summary)
                    let projects = AntigravityConfig.projects(in: root.deletingLastPathComponent().appending(path: "config/projects"))
                    let projectStamp = AntigravityConversations.projectStamp(for: projects)
                    fingerprint = AntigravityConversations.fingerprint(item) + "|projects:" + projectStamp
                    if base.fileFingerprints[source.path] == fingerprint {
                        unchanged(source, old: old)
                        continue
                    }
                    let read = AntigravityConversations.parse(item, projects: projects)
                    let currentSummary = try? AntigravitySummaries.read(summaryDB, sessionIDs: [source.sessionID]).get().first
                    let current = AntigravityConversations.Source(file: file, product: root.lastPathComponent, summary: currentSummary)
                    // The general indexer treats a non-database as a malformed transcript,
                    // not a read failure. It is not a clean empty read for turn-end discovery:
                    // the host may still be replacing it, so preserve the existing retry.
                    guard !read.readFailed, !(read.record == nil && AntigravityConversations.isNotADatabase(file)),
                          AntigravityConversations.fingerprint(current) + "|projects:" + projectStamp == fingerprint else { continue }
                    parsed = read.record
                default: continue
                }
                guard var record = parsed else {
                    // A stable, successfully read empty source is settled discovery, not a
                    // failed read. An explicit turn end still gets its one flush retry.
                    if !requestedIDs.contains(source.id) || retrying.contains(source.id) {
                        verified.insert(source.id)
                    }
                    continue
                }
                guard record.id == source.id else { continue }
                record.verifiedAt = now
                record.searchRevision = source.path + "|" + fingerprint
                updated.append((record, fingerprint))
                verified.insert(source.id)
            }
            let refreshed = Set(updated.map { $0.0.id }).union(verified.intersection(requestedIDs))
            let retry = sources.values.filter { !verified.contains($0.id) }.map { source in
                var source = source
                // Prefetches describe this attempt, never a later flush retry.
                source.codexThread = nil; source.antigravitySummary = nil
                return source
            }
            let associations = codexThreads.isEmpty ? nil : CodexProjectAssociations.read(home: codex, threads: codexThreads)
            return (updated, refreshed, retry, associations)
        }
        let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        guard !Task.isCancelled else { return nil }
        if result.updated.isEmpty, result.retry.isEmpty, requested.isEmpty { return nil }
        let updated = result.updated
        if updated.isEmpty {
            var pass = Pass(index: base, revision: revision)
            pass.refreshedWorkNoteIDs = result.verified
            pass.retryWorkNoteSources = result.retry
            return pass
        }
        var merged = base
        var replacements = updated.map { $0.0 }
        if var associations = result.associations {
            associations.reconcileRegistry(with: &merged)
            replacements = associations.applying(to: replacements, previous: replacements.compactMap { base.record(id: $0.id) })
        }
        let replacedIDs = Set(replacements.map(\.id))
        let replacedPaths = Set(replacements.map(\.transcriptPath))
        for record in replacements {
            if let priorPath = base.record(id: record.id)?.transcriptPath, !replacedPaths.contains(priorPath) {
                merged.fileFingerprints.removeValue(forKey: priorPath)
            }
        }
        merged.sessions.removeAll { replacedIDs.contains($0.id) || replacedPaths.contains($0.transcriptPath) }
        merged.sessions.append(contentsOf: replacements)
        for (record, fingerprint) in updated { merged.fileFingerprints[record.transcriptPath] = fingerprint }
        merged.sessions = Self.rollUpChildren(merged.sessions).sorted {
            ($0.endedAt ?? $0.startedAt ?? .distantPast) > ($1.endedAt ?? $1.startedAt ?? .distantPast)
        }
        let observed = Self.coverageRollup(replacements)
        for (agent, rollup) in Self.coverageRollup(merged.sessions) {
            guard let refreshed = observed[agent] else { continue }
            var coverage = merged.coverage[agent] ?? SessionCoverage()
            // A complete listing saw the indexed population. An incomplete listing can retain
            // unseen cached rows, so only the sources this refresh read establish a lower bound.
            let seen = coverage.readShortfall == nil ? rollup : refreshed
            coverage.filesSeen = max(coverage.filesSeen, agent == .claude ? seen.top : seen.top + seen.children)
            coverage.childFilesSeen = max(coverage.childFilesSeen, seen.children)
            coverage.filesIndexed = rollup.top; coverage.childFilesIndexed = rollup.children
            coverage.recordsPartiallyRead = rollup.partial; coverage.oldest = rollup.oldest; coverage.newest = rollup.newest
            merged.coverage[agent] = coverage
        }
        merged.toolCalibration = ToolTokenCalibration.build(from: merged.sessions)
        merged.builtBy = CodeIdentity.buildFingerprint
        merged.priceTableVersion = Pricing.tableVersion
        let cacheExists = FS.exists(cacheURL)
        let shouldPersist = !cacheExists
            || workNoteCacheWriteInterval <= 0
            || lastCacheWriteAt.map { now.timeIntervalSince($0) >= workNoteCacheWriteInterval } ?? true
        if shouldPersist {
            guard let bytes = Self.encodeCache(merged), !Task.isCancelled else { return nil }
            do {
                try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes.write(to: cacheURL, options: .atomic)
                lastCacheWriteAt = now
                pendingFlush.clear()
            } catch { return nil }
        } else {
            pendingFlush.set(merged, url: cacheURL)
        }
        revision += 1
        acceptedIndex = merged
        var pass = Pass(index: merged, revision: revision, reindexed: updated.count)
        pass.refreshedWorkNoteIDs = result.verified
        pass.retryWorkNoteSources = result.retry
        return pass
    }

    /// A restored record's source, and how to read it again the way its record was built. See `SessionAudit`.
    private struct AuditSource: Sendable {
        var agent: AgentKind
        /// What the record is stored under: the file's own fingerprint, plus the state row's for a Codex thread.
        var fingerprint: String
        var file: URL
        /// "size:mtime" as the walk found it, or "missing:…" for a rollout that was not on disk.
        var fileFingerprint: String
        var bytes: Int64
        var read: @Sendable () -> (record: SessionRecord?, readFailed: Bool)
        /// The file's stamp now, where a record depends on more than the file's own size and mtime (Antigravity's
        /// write-ahead log and transcript); taken as `fileFingerprint` was.
        var restamp: (@Sendable () -> String)? = nil

        /// True when the file no longer carries the fingerprint the walk took. A transcript that was idle when the
        /// walk stat'ed it can be written to before the audit reads it; what the read then finds is newer bytes,
        /// not a wrong cache, and the next scan re-indexes the file because its fingerprint moved.
        var movedSinceWalk: Bool {
            fileFingerprint.hasPrefix("missing:") ? FS.exists(file) : (restamp?() ?? SessionIndexer.fingerprint(file)) != fileFingerprint
        }
    }

    func pass(previous: SessionIndex, historyDays: Int, progress: @Sendable (String) -> Void) async -> Pass {
        await beginMutation()
        defer { endMutation() }
        // Every record this pass reads is stamped with it, which is what places the record in the audit's
        // rotation: all of one scan's records tie, and ties go by path.
        let scanStarted = Date()
        var idx = acceptedIndex ?? previous
        var reindexed = 0, reused = 0
        var refusedCache: CacheRefusal?
        var loadedCacheFromDisk = false
        if !loadedFromDisk {
            loadedFromDisk = true
            if idx.sessions.isEmpty {
                let (cached, why) = Self.classifyCache(FS.readData(cacheURL))
                if let cached {
                    idx = cached
                    loadedCacheFromDisk = true
                    lastCacheWriteAt = FS.modificationDate(cacheURL) ?? scanStarted
                } else {
                    refusedCache = why
                }
            }
            pruneStaleCaches()
        }
        let diskBaseline = (loadedCacheFromDisk || acceptedIndex != nil) ? idx : nil
        let cutoff = Date().addingTimeInterval(-Double(max(1, historyDays)) * 86400)
        var records = idx.byId
        var fingerprints = idx.fileFingerprints
        var coverage: [AgentKind: SessionCoverage] = [:]
        var projectAssociations: CodexProjectAssociations?
        var seenPaths = Set<String>()
        // transcriptPath -> record id, so re-checking an unchanged file is a lookup rather than a scan.
        var idByPath = Dictionary(records.values.map { ($0.transcriptPath, $0.id) }, uniquingKeysWith: { a, _ in a })
        // Every record restored by fingerprint on this pass, with what it takes to read its source again. The
        // audit below re-reads a rotating sample of them. Database rows are never here: each is rebuilt from
        // its store on every pass, so re-reading one would only read the same row twice.
        var auditable: [String: AuditSource] = [:]

        /// `counted` is false for a record the audit rebuilt: it was restored from the cache on this pass, and
        /// the phase line's "loaded" already counts it.
        func upsert(_ r: SessionRecord, fingerprint: String, cacheable: Bool = true, counted: Bool = true) {
            var r = r
            r.verifiedAt = scanStarted
            if r.transcriptPath.hasPrefix("/") { r.searchRevision = "\(r.transcriptPath)|\(fingerprint)" }
            // A transcript may be rewritten with a different session ID. Its path is the source identity;
            // keeping the former ID would count the same file twice after this pass.
            if let former = idByPath[r.transcriptPath], former != r.id,
               records[former]?.transcriptPath == r.transcriptPath { records.removeValue(forKey: former) }
            // Codex moves archived rollouts. If this ID was already seen under another path, the old path
            // must stop pointing at it before another file at that path is indexed.
            if let oldPath = records[r.id]?.transcriptPath, oldPath != r.transcriptPath,
               idByPath[oldPath] == r.id { idByPath.removeValue(forKey: oldPath) }
            records[r.id] = r
            idByPath[r.transcriptPath] = r.id
            // A stream may return records and then fail before EOF. Keep what it yielded for this scan, but
            // never give that partial result a fingerprint that would make the next scan reuse it unchanged.
            if cacheable { fingerprints[r.transcriptPath] = fingerprint }
            else { fingerprints.removeValue(forKey: r.transcriptPath) }
            seenPaths.insert(r.transcriptPath)
            if counted { reindexed += 1 }
        }
        func unchanged(_ path: String, _ fp: String) -> SessionRecord? {
            guard fingerprints[path] == fp, let id = idByPath[path], var r = records[id] else { return nil }
            // Upgrade older cached records without reparsing unchanged transcripts.
            if path.hasPrefix("/") {
                r.searchRevision = "\(path)|\(fp)"
                records[id] = r
            }
            seenPaths.insert(path)
            reused += 1
            return r
        }
        /// `id` is the record the source stands for, where its path alone may not find it: Codex moves a rollout —
        /// compresses it to `.zst` beside itself, archives it — and the read that fails is the first one at the new path.
        /// Looked up by that path alone, nothing was held, and the failed read replaced the last complete record: no
        /// counters, every token priced as fresh input, saved to the cache under a note saying records were kept.
        func holdPreviousAfterReadFailure(_ path: String, id: String? = nil) -> Bool {
            // The listing found the file, but it may have been deleted before the attempted open. In that
            // case the old record really is gone. Otherwise keep the last complete measurement and remove
            // its fingerprint so the next scan retries even if size and mtime stay unchanged.
            guard FS.exists(URL(fileURLWithPath: path)) else { return false }
            if let held = idByPath[path], records[held] != nil {
                seenPaths.insert(path)
                fingerprints.removeValue(forKey: path)
                return true
            }
            // Moved: the record follows its file, so the old path is pruned and the next pass reads the new one.
            guard let id, var record = records[id] else { return false }
            let former = record.transcriptPath
            if idByPath[former] == id { idByPath.removeValue(forKey: former) }
            fingerprints.removeValue(forKey: former)
            record.transcriptPath = path
            records[id] = record
            idByPath[path] = id
            seenPaths.insert(path)
            fingerprints.removeValue(forKey: path)
            return true
        }

        // Claude Code
        if FS.isDirectory(claudeProjectsRoot?.deletingLastPathComponent() ?? AgentKind.claude.homeDirectory) {
            var cov = SessionCoverage()
            let root = claudeProjectsRoot ?? AgentKind.claude.homeDirectory.appending(path: "projects")
            let (files, storeDepth) = ClaudeTranscripts.transcriptFiles(cutoff: cutoff, root: root)
            cov.filesSeen = files.count
            cov.storeOldest = storeDepth.oldest
            cov.recordsOutsideWindow = storeDepth.outsideWindow
            // Claude Code deletes transcripts older than `cleanupPeriodDays`, so no window Herdway asks for can
            // hold more Claude history than this — which is what makes a cross-agent total over 90 days a
            // comparison of 30 days of one agent with 90 of another.
            let retention = ClaudeConfig.retention()
            cov.retentionDays = retention.days
            cov.retentionIsDefault = retention.isDefault
            cov.retentionSource = retention.sourceFile
            let claudeModel = claudeProjectsRoot == nil ? ClaudeConfig().model : nil
            var pending: [(URL, String)] = []
            for f in files {
                let fp = Self.fingerprint(f)
                if unchanged(f.path, fp) != nil {
                    cov.filesIndexed += 1
                    auditable[f.path] = AuditSource(agent: .claude, fingerprint: fp, file: f, fileFingerprint: fp, bytes: SessionAudit.sourceBytes(fp)) {
                        ClaudeTranscripts.parseWithReadStatus(f, settingsModel: claudeModel)
                    }
                } else { pending.append((f, fp)) }
            }
            var done = 0
            var readFailures = 0
            for batch in pending.chunked(8) {
                progress("Indexing Claude sessions (\(done)/\(pending.count))…")
                typealias Parsed = (record: SessionRecord?, path: String, fingerprint: String, readFailed: Bool)
                let results = await withTaskGroup(of: Parsed.self, returning: [Parsed].self) { group in
                    for (f, fp) in batch { group.addTask {
                        let parsed = ClaudeTranscripts.parseWithReadStatus(f, settingsModel: claudeModel)
                        return (parsed.record, f.path, fp, parsed.readFailed)
                    } }
                    var out: [Parsed] = []
                    for await r in group { out.append(r) }
                    return out
                }
                for (r, path, fp, readFailed) in results {
                    if readFailed {
                        readFailures += 1
                        cov.errors += 1
                        if holdPreviousAfterReadFailure(path) { continue }
                    }
                    if let r {
                        upsert(r, fingerprint: fp, cacheable: r.transcriptFullyParsed)
                        cov.filesIndexed += 1
                    } else if !readFailed { cov.filesSkipped += 1 }
                }
                done += batch.count
            }
            // Sub-agent and workflow runs. These are separate API requests against the same account, so leaving
            // them out understates tokens, cost and quota by whatever the session's spawned agents spent.
            let (childFiles, childDepth) = ClaudeTranscripts.childTranscriptFiles(cutoff: cutoff, root: root)
            cov.childFilesSeen = childFiles.count
            cov.storeOldest = [cov.storeOldest, childDepth.oldest].compactMap { $0 }.min()
            cov.recordsOutsideWindow += childDepth.outsideWindow
            var pendingChildren: [(URL, ClaudeTranscripts.ChildContext, String)] = []
            for (f, ctx) in childFiles {
                let fp = Self.fingerprint(f)
                if unchanged(f.path, fp) != nil {
                    cov.childFilesIndexed += 1
                    // The run's context comes from where the walk found it; its `.meta.json` sidecar is read by
                    // the parse, and it is one of the inputs the fingerprint does not cover.
                    auditable[f.path] = AuditSource(agent: .claude, fingerprint: fp, file: f, fileFingerprint: fp, bytes: SessionAudit.sourceBytes(fp)) {
                        ClaudeTranscripts.parseWithReadStatus(f, child: ctx, settingsModel: claudeModel)
                    }
                } else { pendingChildren.append((f, ctx, fp)) }
            }
            done = 0
            for batch in pendingChildren.chunked(8) {
                progress("Indexing Claude sub-agent runs (\(done)/\(pendingChildren.count))…")
                typealias Parsed = (record: SessionRecord?, path: String, fingerprint: String, readFailed: Bool)
                let results = await withTaskGroup(of: Parsed.self, returning: [Parsed].self) { group in
                    for (f, ctx, fp) in batch { group.addTask {
                        let parsed = ClaudeTranscripts.parseWithReadStatus(f, child: ctx, settingsModel: claudeModel)
                        return (parsed.record, f.path, fp, parsed.readFailed)
                    } }
                    var out: [Parsed] = []
                    for await r in group { out.append(r) }
                    return out
                }
                for (r, path, fp, readFailed) in results {
                    if readFailed {
                        readFailures += 1
                        cov.errors += 1
                        if holdPreviousAfterReadFailure(path) { continue }
                    }
                    if let r {
                        upsert(r, fingerprint: fp, cacheable: r.transcriptFullyParsed)
                        cov.childFilesIndexed += 1
                    } else if !readFailed { cov.filesSkipped += 1 }
                }
                done += batch.count
            }
            let unlisted = storeDepth.unlistedDirectories + childDepth.unlistedDirectories
            if !unlisted.isEmpty {
                // A deadline or denied folder is not evidence that its old files were deleted. Keep the
                // records below that folder until a complete walk can confirm their absence. Records in
                // folders that did answer can still be pruned normally.
                Self.retainCachedPaths(records, agent: .claude, below: unlisted, in: &seenPaths)
                cov.sourceListingIncomplete = true
                cov.note = "Some Claude Code transcript folders could not be listed. Previously indexed records were kept where available; session, token, cost and project totals may be incomplete or stale. Rescan after folder access returns."
            }
            if readFailures > 0 {
                cov.sourceReadIncomplete = true
                cov.note = [cov.note, "\(Format.count(readFailures, "Claude Code transcript file")) could not be fully read. Previously indexed records were kept where available; totals may be incomplete or stale. Rescan after file access returns."].compactMap { $0 }.joined(separator: " ")
            }
            coverage[.claude] = cov
        }
        // Codex
        if FS.isDirectory(codexHome ?? AgentKind.codex.homeDirectory) {
            progress("Indexing Codex threads…")
            var cov = SessionCoverage()
            let (threads, storeDepth) = CodexSessions.threads(cutoff: cutoff, home: codexHome ?? AgentKind.codex.homeDirectory)
            projectAssociations = CodexProjectAssociations.read(home: codexHome ?? AgentKind.codex.homeDirectory,
                                                               threads: threads, databaseFailed: storeDepth.degraded != nil)
            cov.filesSeen = threads.count
            cov.storeOldest = storeDepth.oldest
            cov.recordsOutsideWindow = storeDepth.outsideWindow
            var pending: [(CodexSessions.Thread, String)] = []
            var fingerprints: [String: String] = [:]
            for t in threads {
                let url = URL(fileURLWithPath: t.rolloutPath)
                // A Codex record is built from two sources, so it is keyed on both: the rollout, and the
                // state-database row whose title arrives after the rollout is finished. See
                // `CodexSessions.Thread.stateFingerprint`.
                let file = FS.exists(url) ? Self.fingerprint(url) : "missing:\(t.updatedAt.timeIntervalSince1970)"
                let fp = "\(file):\(Self.stableHash(t.stateFingerprint))"
                fingerprints[t.rolloutPath] = fp
                if let cached = unchanged(t.rolloutPath, fp) {
                    cov.filesIndexed += 1
                    // Read again the way it was read. A rollout read in full while it was recent is compared with
                    // a full read of the same bytes, not with the 256 KB tail a thread past 14 days gets now: that
                    // would be a difference in what was read, not in what the file says. A record read from its
                    // tail is re-read by the current rule, which reads it from its tail again.
                    let full = cached.transcriptFullyParsed
                    let detailsReadAt = cached.detailsReadAt
                    let size = SessionAudit.sourceBytes(fp)
                    let tailOnly = !full && !CodexSessions.readsInFull(size: size, updatedAt: t.updatedAt)
                    auditable[t.rolloutPath] = AuditSource(agent: .codex, fingerprint: fp, file: url, fileFingerprint: file,
                                                           bytes: SessionAudit.codexCost(size, tailOnly: tailOnly, path: t.rolloutPath)) {
                        let control = detailsReadAt != nil ? JSONL.ReadControl(length: UInt64(max(0, size))) : nil
                        let built = CodexSessions.indexed(t, readInFull: full ? true : nil, detailControl: control)
                        var record = built.record
                        record?.detailsReadAt = detailsReadAt
                        return (record, built.readFailed)
                    }
                } else { pending.append((t, fp)) }
            }
            var done = 0
            // The quota history this walk goes past. See `QuotaHistory`: the samples are on the very lines
            // the record is built from, so collecting them costs no read that was not already paid for.
            var quotaSamples: [QuotaSample] = []
            var readInFull: Set<String> = []
            typealias Built = (record: SessionRecord?, samples: [QuotaSample], path: String, id: String, fingerprint: String, readFailed: Bool)
            for batch in pending.chunked(8) {
                progress("Indexing Codex threads (\(done)/\(pending.count))…")
                let results = await withTaskGroup(of: Built.self, returning: [Built].self) { group in
                    for (t, fp) in batch {
                        let path = t.rolloutPath, id = "\(AgentKind.codex.rawValue)|\(t.id)"
                        group.addTask {
                            let built = CodexSessions.indexed(t)
                            return (record: built.record, samples: built.samples, path: path, id: id, fingerprint: fp, readFailed: built.readFailed)
                        }
                    }
                    var out: [Built] = []
                    for await r in group { out.append(r) }
                    return out
                }
                for (r, samples, path, id, fp, readFailed) in results {
                    // Even an interrupted rollout can yield valid quota observations. Its harvest marker
                    // stays absent below, so a later successful read can fill the rest of the series.
                    quotaSamples += samples
                    if readFailed {
                        cov.errors += 1
                        if holdPreviousAfterReadFailure(path, id: id) { continue }
                    }
                    if let r {
                        upsert(r, fingerprint: fp, cacheable: !readFailed)
                        cov.filesIndexed += 1
                    } else { cov.filesSkipped += 1 }
                    // Only a rollout read from end to end has given up all of its history. One read from a
                    // 256 KB tail — every rollout over 60 MB, and this Mac has a 389 MB one — is left to the
                    // backfill, which reads a great deal more of it.
                    if r?.transcriptFullyParsed == true { readInFull.insert(path) }
                }
                done += batch.count
            }
            let rollouts = threads.map {
                QuotaHistory.Rollout(path: $0.rolloutPath, fingerprint: fingerprints[$0.rolloutPath] ?? "", endedAt: $0.updatedAt)
            }
            await QuotaHistory.shared.record(quotaSamples, harvested: rollouts.filter { readInFull.contains($0.path) })
            // Everything the walk skipped or truncated, once per rollout, and only while it could still hold
            // a sample inside a window that has not reset.
            await QuotaHistory.shared.harvestCodex(rollouts.filter { !readInFull.contains($0.path) })
            // A store Herdway could not read outranks every other note: it is the one that changes what the
            // numbers beside it mean. See `SQLite.ReadFailure`.
            if let degraded = storeDepth.degraded { cov.note = degraded; cov.storeUnreadable = true }
            else if let mismatch = storeDepth.windowMismatch {
                cov.note = mismatch
                cov.storeWindowMismatch = true
            }
            else if threads.isEmpty { cov.note = "No threads in state database" }
            if cov.errors > 0 {
                cov.sourceReadIncomplete = true
                cov.note = [cov.note, "\(Format.count(cov.errors, "Codex rollout")) could not be fully read. Previously indexed records were kept where available; totals may be incomplete or stale. Rescan after file access returns."].compactMap { $0 }.joined(separator: " ")
            }
            coverage[.codex] = cov
        }
        // OpenCode
        let cursorRoot = cursorUserDirectory ?? CursorSessions.userDirectory
        if FS.isDirectory(cursorRoot) {
            progress("Indexing Cursor conversations…")
            let listing = CursorSessions.sessions(root: cursorRoot, cutoff: cutoff)
            let cachedCursorIDs = Set(records.values.filter { $0.agent == .cursor }.map(\.id))
            var cov = SessionCoverage()
            cov.filesSeen = listing.records.count
            cov.storeOldest = listing.depth.oldest
            cov.recordsOutsideWindow = listing.depth.outsideWindow
            func cursorSourceUnavailable(_ dependencies: [String]) -> Bool {
                dependencies.contains { path in
                    listing.failedSources.contains(path) || listing.depth.unlistedDirectories.contains { directory in
                        path.hasPrefix(directory.hasSuffix("/") ? directory : directory + "/")
                    }
                }
            }
            for record in listing.records {
                // A readable workspace's title-only fallback cannot replace the complete cached row when
                // its backing database refused; neither can a body without its unreadable workspace mapping.
                // Nor can it replace one whose own row could not be read this time, which is held alone.
                if let previous = records[record.id], listing.unreadableComposers.contains(record.sessionId)
                    || cursorSourceUnavailable(previous.sourceStorePaths ?? CursorSessions.source(from: previous.transcriptPath).map { [$0.db.path] } ?? []) {
                    seenPaths.insert(previous.transcriptPath)
                    continue
                }
                upsert(record, fingerprint: "db:\(record.endedAt?.timeIntervalSince1970 ?? 0)")
            }
            // One refused workspace must not conceal deletions in another that answered successfully.
            var held = 0
            for record in records.values where record.agent == .cursor && cachedCursorIDs.contains(record.id) {
                guard let source = CursorSessions.source(from: record.transcriptPath) else { continue }
                let dependencies = record.sourceStorePaths ?? [source.db.path]
                guard cursorSourceUnavailable(dependencies) || listing.unreadableComposers.contains(record.sessionId) else { continue }
                seenPaths.insert(record.transcriptPath)
                held += 1
            }
            cov.storeUnreadable = !listing.failedSources.isEmpty
            cov.sourceListingIncomplete = listing.depth.listingIncomplete
            cov.errors = listing.failedSources.count
            if let failure = listing.depth.degraded {
                cov.note = Self.unreadableDatabaseNote(failure, held: held)
            }
            if listing.depth.listingIncomplete {
                cov.note = [cov.note, "Some Cursor workspace folders could not be listed. Previously indexed conversations were kept where available; totals may be incomplete or stale. Rescan after folder access returns."].compactMap { $0 }.joined(separator: " ")
            }
            cov.note = [cov.note, "Cursor conversations are indexed from local app storage; token usage and API-rate cost are unavailable."].compactMap { $0 }.joined(separator: " ")
            coverage[.cursor] = cov
        }

        let ocdb = openCodeDatabase ?? SessionStores.openCodeDatabase
        if FS.exists(ocdb) {
            progress("Indexing OpenCode sessions…")
            var cov = SessionCoverage()
            let (rows, storeDepth) = OpenCodeSessionsReader.sessions(db: ocdb, cutoff: cutoff)
            cov.filesSeen = rows.count
            cov.storeOldest = storeDepth.oldest
            cov.recordsOutsideWindow = storeDepth.outsideWindow
            for r in rows { upsert(r, fingerprint: "db:\(r.endedAt?.timeIntervalSince1970 ?? 0)"); cov.filesIndexed += 1 }
            if let degraded = storeDepth.degraded {
                let held = Self.retainCachedDatabaseRows(records, agent: .opencode, cutoff: cutoff, in: &seenPaths)
                cov.note = Self.unreadableDatabaseNote(degraded, held: held)
                cov.storeUnreadable = true
            }
            coverage[.opencode] = cov
        }
        // Antigravity
        let antigravityData = antigravityRoots ?? AgentKind.antigravity.dataDirectories
        if antigravityData.contains(where: { FS.isDirectory($0) }) {
            progress("Indexing Antigravity conversations…")
            var cov = SessionCoverage()
            let listing = AntigravityConversations.listing(cutoff: cutoff, roots: antigravityData)
            // Registered projects, read beside the data folders so a fixture tree carries its own.
            let projects = AntigravityConfig.projects(in: (antigravityData.first?.deletingLastPathComponent() ?? AntigravityLayout.geminiFolder).appending(path: "config/projects"))
            // A conversation can name only a project id. Moving or removing its registered folder changes the
            // record even while its database and summary stay untouched; encrypted records have no cache audit.
            let projectStamp = AntigravityConversations.projectStamp(for: projects)
            cov.filesSeen = listing.sources.count
            cov.storeOldest = listing.depth.oldest
            cov.recordsOutsideWindow = listing.depth.outsideWindow
            var readFailures = 0, malformed = 0
            for source in listing.sources {
                let fp = AntigravityConversations.fingerprint(source) + "|projects:" + projectStamp
                let path = source.file.path
                if unchanged(path, fp) != nil {
                    cov.filesIndexed += 1
                    if !source.isEncrypted {
                        auditable[path] = AuditSource(agent: .antigravity, fingerprint: fp, file: source.file,
                                                      fileFingerprint: AntigravityConversations.sourceStamp(source.file), bytes: FS.fileSize(source.file),
                                                      read: { AntigravityConversations.parse(source, projects: projects) },
                                                      restamp: { AntigravityConversations.sourceStamp(source.file) })
                    }
                    continue
                }
                var parsed = AntigravityConversations.parse(source, projects: projects)
                // Keep previously indexed metadata during a failed summary read. On a first scan,
                // a companion transcript can still supply the prompts, replies and times.
                if source.isEncrypted && source.summary == nil && !listing.unreadableIndexes.isEmpty { parsed.readFailed = true }
                if parsed.readFailed {
                    readFailures += 1
                    cov.errors += 1
                    if holdPreviousAfterReadFailure(path) { continue }
                }
                if let r = parsed.record { upsert(r, fingerprint: fp, cacheable: !parsed.readFailed); cov.filesIndexed += 1 }
                else if !parsed.readFailed, AntigravityConversations.isNotADatabase(source.file) { cov.errors += 1; malformed += 1 }
                else if !parsed.readFailed { cov.filesSkipped += 1 }   // nothing was asked in it
            }
            if malformed > 0 {
                cov.note = [cov.note, "\(Format.count(malformed, "Antigravity conversation file")) \(malformed == 1 ? "is" : "are") not a database and \(malformed == 1 ? "was" : "were") skipped."].compactMap { $0 }.joined(separator: " ")
            }
            if listing.depth.listingIncomplete {
                Self.retainCachedPaths(records, agent: .antigravity, below: listing.depth.unlistedDirectories, in: &seenPaths)
                cov.sourceListingIncomplete = true
                // Added to, as every note after it is: assigned, it erased the files found not to be databases.
                cov.note = [cov.note, "Some Antigravity conversation folders could not be listed. Previously indexed records were kept where available; session, token and project totals may be incomplete or stale. Rescan after folder access returns."].compactMap { $0 }.joined(separator: " ")
            }
            if readFailures > 0 {
                cov.sourceReadIncomplete = true
                cov.note = [cov.note, "\(Format.count(readFailures, "Antigravity conversation")) could not be read. Previously indexed records were kept where available; totals may be incomplete or stale. Rescan after file access returns."].compactMap { $0 }.joined(separator: " ")
            }
            if !listing.unreadableIndexes.isEmpty {
                cov.note = [cov.note, "\(Format.count(listing.unreadableIndexes.count, "Antigravity conversation index", "Antigravity conversation indexes")) \(listing.unreadableIndexes[0].failure.clause), so titles, folders and parents may be missing."].compactMap { $0 }.joined(separator: " ")
            }
            let encrypted = listing.sources.filter(\.isEncrypted).count
            if encrypted > 0 {
                cov.note = [cov.note, "\(Format.count(encrypted, "conversation")) from before Antigravity's SQLite records \(encrypted == 1 ? "is" : "are") stored encrypted. Herdway reads available index entries and companion transcripts. Token counts are unavailable."].compactMap { $0 }.joined(separator: " ")
            }
            coverage[.antigravity] = cov
        }
        // Copilot CLI
        let copilotDB = copilotDatabase ?? SessionStores.copilotDatabase
        if FS.exists(copilotDB) {
            progress("Indexing Copilot sessions…")
            var cov = SessionCoverage()
            let (rows, storeRows, storeDepth) = CopilotSessions.sessions(db: copilotDB, cutoff: cutoff)
            cov.filesSeen = rows.count
            cov.storeOldest = storeDepth.oldest
            cov.recordsOutsideWindow = storeDepth.outsideWindow
            for r in rows { upsert(r, fingerprint: "db:\(r.endedAt?.timeIntervalSince1970 ?? 0)"); cov.filesIndexed += 1 }
            // "Unreadable" and "older than the window" are different problems, and only one of them is a bug
            // worth the user's time.
            if let degraded = storeDepth.degraded {
                let held = Self.retainCachedDatabaseRows(records, agent: .copilot, cutoff: cutoff, in: &seenPaths)
                cov.note = Self.unreadableDatabaseNote(degraded, held: held)
            } else if !rows.isEmpty {
                // "Token usage is not recorded by Copilot CLI" was said of every session while the store and the
                // logs held it. What is left unrecorded is a session that was prompted (it has a turn) and that
                // neither a usage row nor its log accounts for; one nobody prompted spent nothing.
                let unrecorded = rows.filter { $0.turns > 0 && !$0.effectiveUsageAvailability.hasAny }.count
                cov.note = unrecorded == 0 ? nil
                    : "No token record for \(Format.count(unrecorded, "session")). Copilot CLI records usage per request from 1.0.69; before that only in the summary it writes when a session ends, and before 0.0.422 not at all."
            } else {
                cov.note = storeRows > 0 ? "\(storeRows) session\(storeRows == 1 ? "" : "s") in the store, none inside the last \(max(1, historyDays)) days"
                    : "Store present but no readable sessions"
            }
            cov.storeUnreadable = storeDepth.degraded != nil
            coverage[.copilot] = cov
        }

        // Cache audit: read a rotating sample of the restored records' sources again and compare. See
        // `SessionAudit` for why, and `SessionAudit.Policy.standard` for what it costs.
        var auditResults: [AgentKind: SessionAuditCoverage] = [:]
        var auditedPaths: [String] = []
        var restored: [SessionAudit.Entry] = []
        for (path, source) in auditable {
            guard let id = idByPath[path], let r = records[id], r.transcriptPath == path else { continue }
            restored.append(SessionAudit.Entry(path: path, verifiedAt: r.verifiedAt, bytes: source.bytes))
        }
        var toAudit = SessionAudit.select(restored, policy: auditPolicy).map(\.path)
        while !toAudit.isEmpty {
            var done = 0
            for batch in toAudit.chunked(8) {
                progress("Re-verifying cached sessions (\(done)/\(toAudit.count))…")
                let jobs = batch.compactMap { path in auditable[path].map { (path: path, source: $0) } }
                typealias Reread = (path: String, record: SessionRecord?, readFailed: Bool, moved: Bool)
                let reads = await withTaskGroup(of: Reread.self, returning: [String: Reread].self) { group in
                    for job in jobs {
                        let source = job.source, path = job.path
                        group.addTask {
                            let r = source.read()
                            return (path, r.record, r.readFailed, source.movedSinceWalk)
                        }
                    }
                    var out: [String: Reread] = [:]
                    for await r in group { out[r.path] = r }
                    return out
                }
                // Applied in rotation order rather than completion order, so two runs over the same bytes agree.
                for path in batch {
                    guard let source = auditable[path], let result = reads[path], let id = idByPath[path],
                          let cached = records[id], cached.transcriptPath == path else { continue }
                    auditedPaths.append(path)
                    // Newer bytes, not a wrong cache: nothing was verified and nothing is counted. The record stays
                    // as it was restored and unstamped, and its stored fingerprint no longer matches the file, so
                    // the next scan re-indexes it the ordinary way.
                    if result.moved { continue }
                    var outcome = auditResults[source.agent] ?? SessionAuditCoverage()
                    outcome.checked += 1
                    if result.readFailed {
                        // The same rule as a failed read on the main path: keep the last complete record and drop
                        // its fingerprint, so the next scan reads the file again. A file that is gone is gone.
                        outcome.unreadable += 1
                        if !holdPreviousAfterReadFailure(path) { seenPaths.remove(path); fingerprints.removeValue(forKey: path) }
                    } else if let fresh = result.record {
                        let differed = SessionAudit.differences(cached: cached, fresh: fresh)
                        if differed.isEmpty {
                            records[cached.id]?.verifiedAt = scanStarted
                        } else {
                            outcome.repaired += 1
                            outcome.differed = Array(Set(outcome.differed).union(differed)).sorted()
                            upsert(fresh, fingerprint: source.fingerprint, counted: false)
                        }
                    } else {
                        // A source that now yields no record at all is what a fresh index would drop.
                        outcome.repaired += 1
                        outcome.differed = Array(Set(outcome.differed).union([SessionAudit.vanished])).sorted()
                        seenPaths.remove(path)
                        fingerprints.removeValue(forKey: path)
                    }
                    auditResults[source.agent] = outcome
                }
                done += batch.count
            }
            // One record that differs is repaired where it stands. An agent whose sample differed this often is
            // not: whatever made those records wrong — an input outside the fingerprint, files restored with
            // their old dates — is unlikely to have stopped at the ones the rotation happened to reach, so every
            // cached record of that agent is read again now, on this scan, rather than over the next hundred.
            let suspects = auditResults.filter { $0.value.repaired >= auditPolicy.suspectMismatches && !$0.value.rereadAll }.keys
            for agent in suspects { auditResults[agent]?.rereadAll = true }
            let audited = Set(auditedPaths)
            toAudit = auditable.filter { suspects.contains($0.value.agent) && !audited.contains($0.key) }.keys.sorted()
        }
        for (agent, outcome) in auditResults {
            guard var cov = coverage[agent] else { continue }
            cov.audit = outcome
            if outcome.unreadable > 0 {
                cov.errors += outcome.unreadable
                cov.sourceReadIncomplete = true
                cov.note = [cov.note, SessionAudit.unreadableNote(outcome.unreadable, agent: agent)].compactMap { $0 }.joined(separator: " ")
            }
            coverage[agent] = cov
        }

        // Prune: sources gone or outside the window. Database rows join seenPaths in upsert too; the `db:`
        // prefix is only an identity and must not keep a row the agent deleted (or a removed store) alive.
        // Failed reads retain only previously measured rows and mark their coverage as stale; successful
        // empty reads and removed stores still prune. A record with no timestamp at all cannot be aged out —
        // it would be dropped for having no date rather than for being old, which is how 45 Copilot sessions
        // disappeared between being read and being counted.
        let kept = records.values.filter { r in
            let stillThere = seenPaths.contains(r.transcriptPath)
            guard let anchor = r.endedAt ?? r.startedAt else { return stillThere }
            return anchor >= cutoff && stillThere
        }
        if var associations = projectAssociations {
            associations.reconcileRegistry(with: &idx)
            projectAssociations = associations
        }
        let associated = projectAssociations?.applying(to: kept, previous: idx.sessions) ?? kept
        idx.sessions = Self.rollUpChildren(associated).sorted { ($0.endedAt ?? $0.startedAt ?? .distantPast) > ($1.endedAt ?? $1.startedAt ?? .distantPast) }
        idx.fileFingerprints = fingerprints.filter { seenPaths.contains($0.key) }
        // Counted from the records, not from the walk: Codex's child threads live in the same store as its
        // sessions, so the Codex branch cannot tell them apart while it reads them, and the header said
        // "1,623 indexed" for 655 sessions and 968 spawned threads.
        let rollup = Self.coverageRollup(idx.sessions)
        for (k, var cov) in coverage {
            let r = rollup[k] ?? AgentRollup()
            cov.filesIndexed = r.top
            cov.childFilesIndexed = r.children
            cov.childFilesSeen = max(cov.childFilesSeen, cov.childFilesIndexed)
            cov.oldest = r.oldest; cov.newest = r.newest
            cov.recordsPartiallyRead = r.partial
            coverage[k] = cov
        }
        idx.coverage = coverage
        idx.requestedHistoryDays = max(1, historyDays)
        // Built from every record on every pass, like the child roll-up: a session that dropped out of the
        // window must take its pairs with it.
        idx.toolCalibration = ToolTokenCalibration.build(from: idx.sessions)
        idx.indexedAt = Date()
        idx.scanStartedAt = scanStarted
        idx.priceTableVersion = Pricing.tableVersion
        // Every record in `idx` was either parsed by this process or restored from a cache this build wrote —
        // `adoptableCache` allows no third case — so the stamp is this build either way. Set rather than
        // inherited, so it cannot depend on how `previous` was obtained.
        idx.builtBy = CodeIdentity.buildFingerprint
        // What the audit did on this pass, added to what it has done since this build first indexed, and how
        // many scans the rotation now needs to read every reusable record again.
        idx.audit.record(auditResults, at: scanStarted)
        let rotation = SessionAudit.entries(idx)
        idx.audit.candidates = rotation.count
        idx.audit.periodScans = SessionAudit.period(rotation, policy: auditPolicy)
        idx.audit.oldestVerified = rotation.compactMap(\.verifiedAt).min()
        let unchangedFromDisk: Bool = {
            guard let baseline = diskBaseline,
                  FS.exists(cacheURL),
                  refusedCache == nil,
                  !pendingFlush.hasPending,
                  reindexed == 0,
                  auditedPaths.isEmpty else { return false }
            return idx.fileFingerprints == baseline.fileFingerprints
                && idx.sessions == baseline.sessions
                && idx.coverage == baseline.coverage
                && idx.managedProjectPaths == baseline.managedProjectPaths
                && idx.registeredCodexProjectPaths == baseline.registeredCodexProjectPaths
                && idx.requestedHistoryDays == baseline.requestedHistoryDays
                && idx.builtBy == baseline.builtBy
                && idx.priceTableVersion == baseline.priceTableVersion
                && idx.audit == baseline.audit
        }()
        if !unchangedFromDisk, let d = Self.encodeCache(idx) {
            do {
                try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try d.write(to: cacheURL, options: [.atomic])
                lastCacheWriteAt = Date()
                pendingFlush.clear()
            } catch {
                // Keep the unsaved index queued so a subsequent pass or orderly exit retries the write.
                pendingFlush.set(idx, url: cacheURL)
            }
        }
        revision += 1
        acceptedIndex = idx
        return Pass(index: idx, revision: revision, reindexed: reindexed, reused: reused, refusedCache: refusedCache, auditedPaths: auditedPaths)
    }

    /// A failed directory listing says nothing about old files below it. Scope retention to that subtree so
    /// a deletion in a folder that did answer still takes effect on this pass.
    private static func retainCachedPaths(_ records: [String: SessionRecord], agent: AgentKind,
                                          below directories: [String], in seenPaths: inout Set<String>) {
        for r in records.values where r.agent == agent && directories.contains(where: {
            r.transcriptPath.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/")
        }) { seenPaths.insert(r.transcriptPath) }
    }

    /// A database read that failed cannot prove a row was deleted. Keep only this agent's previous rows in
    /// the selected window until a successful query can answer that question; a removed store still prunes.
    private static func retainCachedDatabaseRows(_ records: [String: SessionRecord], agent: AgentKind,
                                                 cutoff: Date, in seenPaths: inout Set<String>) -> Int {
        var held = 0
        for r in records.values where r.agent == agent && r.transcriptPath.hasPrefix("db:\(agent.rawValue):") {
            if let anchor = r.endedAt ?? r.startedAt, anchor < cutoff { continue }
            seenPaths.insert(r.transcriptPath)
            held += 1
        }
        return held
    }

    private static func unreadableDatabaseNote(_ failure: String, held: Int) -> String {
        guard held > 0 else { return failure }
        return "\(failure) \(Format.count(held, "previously indexed session")) \(held == 1 ? "was" : "were") kept; those totals may be stale until a successful rescan."
    }

    /// The per-agent numbers `coverage` finishes with, in one walk.
    ///
    /// It used to be four expressions per agent — `filter` to an array of whole records, `filter` that,
    /// `compactMap` twice — so up to twenty-four arrays of up to 3,364 records each were built to produce five
    /// integers and two dates.
    struct AgentRollup: Equatable { var top = 0, children = 0, partial = 0; var oldest: Date?; var newest: Date? }

    static func coverageRollup(_ records: [SessionRecord]) -> [AgentKind: AgentRollup] {
        var rollup: [AgentKind: AgentRollup] = [:]
        for s in records {
            var r = rollup[s.agent] ?? AgentRollup()
            if s.isChild { r.children += 1 } else {
                r.top += 1
                if let d = s.startedAt, d < (r.oldest ?? .distantFuture) { r.oldest = d }
                if let d = s.endedAt, d > (r.newest ?? .distantPast) { r.newest = d }
            }
            // Counted from the records themselves rather than from the reader that made them, so it stays
            // right for records restored from the cache as well as ones parsed on this pass.
            if !s.transcriptFullyParsed { r.partial += 1 }
            rollup[s.agent] = r
        }
        return rollup
    }

    /// Everything the cache holds except the records, so the header can be encoded on its own.
    private struct CacheHeader: Encodable {
        var indexedAt: Date?
        var toolCalibration: ToolTokenCalibration
        var coverage: [AgentKind: SessionCoverage]
        var fileFingerprints: [String: String]
        var managedProjectPaths: Set<String>
        var registeredCodexProjectPaths: Set<String>?
        var requestedHistoryDays: Int
        /// Missing from the header on the first round-7 build, so every launch found a cache stamped 0 and
        /// re-indexed for 56 s. The header is written by hand; a field added to `SessionIndex` has to be added
        /// here too, and `cacheHeaderCarriesThePriceTableVersion` in `RoundSevenTests` is what notices.
        var priceTableVersion: Int
        /// The build that wrote it. Absent from the header means a build older than the stamp, which
        /// `adoptableCache` refuses exactly as it refuses a different one.
        var builtBy: String
        /// The cache audit's ledger. Absent means none yet, which `SessionIndex` decodes as an empty one.
        var audit: SessionAuditLedger
    }

    /// The session cache, encoded a record at a time.
    ///
    /// The bytes are the same document `JSONEncoder().encode(idx)` produced — the same keys with the same
    /// values, only in a different order — so `JSONDecoder().decode(SessionIndex.self, from:)` still reads it
    /// and no cache version changes. What changes is the peak. `JSONEncoder` works over the whole value it is
    /// handed; this hands it one record at a time, so what stands at once is one record's worth plus the
    /// output buffer that was going to be written anyway. Measured two ways: `encodingARecordAtATimeCostsLess`
    /// in `MemoryRoundTests` runs both encoders over a 3,000-record index and compares the footprint each
    /// costs, and the app's own launch stamps put the write at **+8.0 MB** for a 7.7 MB file (227.9 MB before
    /// the encode, 235.9 MB after).
    ///
    /// Returns nil only if a record cannot be encoded, which is what `try?` around the old call meant too:
    /// no cache is written and the next launch re-indexes.
    static func encodeCache(_ idx: SessionIndex) -> Data? {
        let encoder = JSONEncoder()
        let header = CacheHeader(indexedAt: idx.indexedAt, toolCalibration: idx.toolCalibration,
                                 coverage: idx.coverage, fileFingerprints: idx.fileFingerprints, managedProjectPaths: idx.managedProjectPaths,
                                 registeredCodexProjectPaths: idx.registeredCodexProjectPaths,
                                 requestedHistoryDays: idx.requestedHistoryDays, priceTableVersion: idx.priceTableVersion,
                                 builtBy: idx.builtBy, audit: idx.audit)
        guard let headerBytes = try? encoder.encode(header), headerBytes.first == UInt8(ascii: "{"),
              headerBytes.last == UInt8(ascii: "}") else { return nil }
        var out = Data()
        // Two bytes per character of the finished file is the wrong guess in only one direction, and growing
        // a `Data` past its capacity copies the whole of it.
        out.reserveCapacity(idx.sessions.count * 2_400 + headerBytes.count + 16)
        out.append(contentsOf: Array("{\"sessions\":[".utf8))
        for (i, record) in idx.sessions.enumerated() {
            guard let bytes = try? encoder.encode(record) else { return nil }
            if i > 0 { out.append(UInt8(ascii: ",")) }
            out.append(bytes)
        }
        out.append(UInt8(ascii: "]"))
        // `{"a":1}` minus its opening brace is `"a":1}`, which is exactly what follows a comma here. A header
        // that encoded to `{}` would leave a trailing comma; `requestedHistoryDays` is not optional so that
        // cannot happen, and the guard says so rather than trusting it.
        if headerBytes.count > 2 {
            out.append(UInt8(ascii: ","))
            out.append(headerBytes.dropFirst())
        } else {
            out.append(UInt8(ascii: "}"))
        }
        return out
    }

    static func fingerprint(_ url: URL) -> String {
        "\(FS.fileSize(url)):\(FS.modificationDate(url)?.timeIntervalSince1970 ?? 0)"
    }

    /// FNV-1a over the UTF-8 bytes. Swift's own `hashValue` is seeded per process, so a cache written by one
    /// launch would miss on every entry in the next — the fingerprints are stored on disk.
    static func stableHash(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x1000_0000_01b3 }
        return String(h, radix: 36)
    }

    /// Stamps each session with what the agents it spawned spent, recursively (a workflow agent can spawn its
    /// own), and gives every run the project of the session that started it.
    ///
    /// Recomputed from the whole record set on every pass, and every stamp is cleared first: a parent whose own
    /// transcript did not change still has to lose the tokens of a child that has since been deleted by
    /// `cleanupPeriodDays` or has fallen outside the window, or it would keep reporting spend that is no longer
    /// in the index.
    ///
    /// The roll-up is for attribution only. Totals, the daily chart and per-project usage sum every record, so
    /// they already include children — adding `childUsage` there as well would count the same tokens twice.
    /// Duplicate identities keep their first record and position, so each session remains one table row.
    static func rollUpChildren(_ records: [SessionRecord]) -> [SessionRecord] {
        let unreadAgents = Set(FileEditCoverage.readings(records).filter { $0.value.unread }.keys)
        var byId = [String: SessionRecord](minimumCapacity: records.count)
        var orderedIDs: [String] = []
        orderedIDs.reserveCapacity(records.count)
        for r in records where byId[r.id] == nil {
            var r = r
            r.fileEditsUnread = unreadAgents.contains(r.agent) ? true : nil
            // An orphan must not retain a previous parent's association after that parent leaves the index.
            if r.projectAssociation?.evidence == .parent {
                r.projectAssociation = r.projectAssociation?.managedWorkingDirectory == true
                    ? ProjectAssociation(location: .unknown, evidence: .unavailable,
                                         issue: "The parent conversation is not in this history window.", managedWorkingDirectory: true)
                    : nil
            }
            r.childUsage = TokenUsage(); r.childCost = nil; r.childCount = 0
            r.childUsageUnrecorded = 0; r.childUsagePartial = 0
            r.filesChangedInTree = r.filesChanged
            r.fileEditsIncompleteInTree = r.fileEditsUnread == true || (r.fileEditsUnplaced ?? 0) > 0 ? true : nil
            byId[r.id] = r
            orderedIDs.append(r.id)
        }
        // RunRoots makes cyclic records independent roots and attaches an orphan's descendants to the
        // highest record still present. Use that same forest for usage, files and project inheritance.
        let roots = RunRoots.map(records)
        let childIds = childIdsByParent(byId.values.filter { roots[$0.id] != $0.id })
        guard !childIds.isEmpty else { return orderedIDs.compactMap { byId[$0] } }

        // Inherit organization, preserving each run's cwd and independent membership. Iterate the separate
        // ID array: a dictionary keys view would force a copy of the entire dictionary on every mutation.
        for id in orderedIDs where roots[id] == id {
            inheritProject(from: id, childIds: childIds, into: &byId)
        }

        // Deepest first, so a grandchild's total is already folded into its parent when the parent is folded
        // into the root session.
        var totals: [String: (usage: TokenUsage, cost: Double?, count: Int, unrecorded: Int, partial: Int)] = [:]
        // An explicit postorder avoids consuming one stack frame per nested run. Every edge here is
        // acyclic, and each record is visited once even when a parent is outside the history window.
        var stack = orderedIDs.filter { roots[$0] == $0 }
        var postorder: [String] = []
        while let id = stack.popLast() {
            postorder.append(id)
            stack.append(contentsOf: childIds[id] ?? [])
        }
        for id in postorder.reversed() {
            var usage = TokenUsage()
            var cost: Double? = 0
            var count = 0
            var unrecorded = 0, partial = 0
            for cid in childIds[id] ?? [] {
                guard let c = byId[cid], let sub = totals[cid] else { continue }
                usage += c.usage + sub.usage
                count += 1 + sub.count
                unrecorded += (c.effectiveUsageAvailability.hasAny ? 0 : 1) + sub.unrecorded
                partial += (c.effectiveUsageAvailability.isPartial ? 1 : 0) + sub.partial
                // One unpriced descendant makes the whole subtree unpriced, the same rule `costEstimate` uses.
                if let running = cost, let own = c.costEstimate, let below = sub.cost { cost = running + own + below } else { cost = nil }
            }
            totals[id] = (usage, cost, count, unrecorded, partial)
        }
        for (id, t) in totals where t.count > 0 {
            guard var r = byId[id] else { continue }
            r.childUsage = t.usage; r.childCost = t.cost; r.childCount = t.count
            r.childUsageUnrecorded = t.unrecorded; r.childUsagePartial = t.partial
            byId[id] = r
        }
        // The files a session and everything under it changed, each once (T98): a file the session and a run it
        // spawned both edited is one file. Only for a record that was itself read for edits — a parent read from its
        // tail says "not read", whatever its runs hold.
        for id in Array(childIds.keys) {
            guard var r = byId[id], r.fileEditsUnread != true, let own = r.fileEdits else { continue }
            var paths = Set<String>()
            for (path, tally) in own where tally.wasChanged { paths.insert(path) }
            var minimum = r.filesChanged ?? 0
            var unplaced = r.fileEditsUnplaced ?? 0
            var incomplete = unplaced > 0 || (r.fileEditsBeyondCap ?? 0) > 0
            var stack = childIds[id] ?? []
            var seen = Set<String>([id])
            while let cid = stack.popLast() {
                guard seen.insert(cid).inserted, let child = byId[cid] else { continue }
                if child.fileEditsUnread != true {
                    for (path, tally) in child.fileEdits ?? [:] where tally.wasChanged { paths.insert(path) }
                }
                minimum = max(minimum, child.filesChanged ?? 0)
                unplaced += child.fileEditsUnplaced ?? 0
                incomplete = incomplete || child.fileEditsUnread == true || child.fileEdits == nil || (child.fileEditsUnplaced ?? 0) > 0 || (child.fileEditsBeyondCap ?? 0) > 0
                stack.append(contentsOf: childIds[cid] ?? [])
            }
            // Paths beyond a record's cap may overlap another run's paths. Their counts cannot be summed;
            // the union is at least the largest member's count and at least the union of located paths.
            r.filesChangedInTree = max(paths.count, minimum, unplaced > 0 ? 1 : 0)
            r.fileEditsIncompleteInTree = incomplete ? true : nil
            byId[id] = r
        }
        return orderedIDs.compactMap { byId[$0] }
    }

    /// Record id of a run's spawner → the ids it spawned directly.
    ///
    /// Takes any sequence, so `rollUpChildren` can hand it `byId.values` instead of copying all 3,364 records
    /// into an array first for a walk that reads two fields of each.
    static func childIdsByParent(_ records: some Sequence<SessionRecord>) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for r in records where r.isChild {
            guard let p = r.parentSessionId else { continue }
            out["\(r.agent.rawValue)|\(p)", default: []].append(r.id)
        }
        return out
    }

    /// Pushes a session's project down its whole subtree, for runs that have none of their own.
    private static func inheritProject(from rootId: String, childIds: [String: [String]], into byId: inout [String: SessionRecord]) {
        guard let root = byId[rootId] else { return }
        var stack = (childIds[rootId] ?? []).map { ($0, root.effectiveProjectAssociation) }
        var seen = Set<String>([rootId])
        while let (id, inherited) = stack.popLast() {
            guard seen.insert(id).inserted, var r = byId[id] else { continue }
            if inherited.location != .unknown, r.projectAssociation?.hasIndependentEvidence != true {
                var association = inherited
                association.evidence = .parent
                association.managedWorkingDirectory = r.projectAssociation?.managedWorkingDirectory ?? false
                r.projectAssociation = association
                byId[id] = r
            }
            stack.append(contentsOf: (childIds[id] ?? []).map { ($0, r.effectiveProjectAssociation) })
        }
    }
}

/// A spawned run's top-level session: what "a session" means to every count below. A run a session spawned shares its
/// window, its prompts and its person, so a sub-agent hitting a limit is the same session hitting it.
enum RunRoots {
    /// Record id → its top-level session's record id.
    static func map(_ records: [SessionRecord]) -> [String: String] {
        var byID: [String: SessionRecord] = [:]
        for r in records where byID[r.id] == nil { byID[r.id] = r }
        var out: [String: String] = [:]
        for r in records where out[r.id] == nil {
            var current = r.id
            var path: [String] = []
            var positions: [String: Int] = [:]
            while true {
                if let root = out[current] {
                    for id in path { out[id] = root }
                    break
                }
                if let cycle = positions[current] {
                    // No top-level session exists in a malformed cycle. Keep its members as their own
                    // roots, as RunTree does for orphan groups; runs leading into it attach to the first
                    // cycle member they name. The result does not depend on the input order.
                    for id in path[cycle...] { out[id] = id }
                    for id in path[..<cycle] { out[id] = current }
                    break
                }
                positions[current] = path.count
                path.append(current)
                guard let record = byID[current], let parent = record.parentSessionId,
                      let up = byID["\(record.agent.rawValue)|\(parent)"] else {
                    // A parent outside the indexed window leaves the highest present run as an orphan
                    // root. Cache the whole path so a deep tree is walked only once, with no depth cap.
                    for id in path { out[id] = current }
                    break
                }
                current = up.id
            }
        }
        return out
    }
}

/// Grouping a set of records into the sessions a person started and everything those sessions spawned.
///
/// One implementation, because there were three: the index stamped a recursive total, the quota card built a
/// one-level grouping with an "orphan" branch that fired for grandchildren whose parent was right there in the
/// window, and the Doctor built a third that had no orphan branch at all and silently dropped those runs from a
/// finding whose own text claimed to include them.
enum RunTree {
    /// One session and every run beneath it, at any depth, restricted to the records handed in.
    struct Group {
        let root: SessionRecord
        let descendants: [SessionRecord]
        /// True when the root is itself a spawned run whose own parent is not in this set — a session that
        /// started before the window but was still spending inside it.
        let rootIsOrphan: Bool

        var descendantTokens: Int { descendants.reduce(0) { $0 + $1.usage.total } }
        var tokens: Int { root.usage.total + descendantTokens }
        var count: Int { descendants.count }
    }

    /// Every record appears in exactly one group, so the groups' tokens sum to the set's tokens.
    static func groups(_ records: [SessionRecord]) -> [Group] {
        let roots = RunRoots.map(records)
        var seen = Set<String>()
        var rootRecords: [SessionRecord] = []
        var descendants: [String: [SessionRecord]] = [:]
        for record in records where seen.insert(record.id).inserted {
            let root = roots[record.id] ?? record.id
            if root == record.id { rootRecords.append(record) }
            else { descendants[root, default: []].append(record) }
        }
        return rootRecords.map {
            Group(root: $0, descendants: descendants[$0.id] ?? [], rootIsOrphan: $0.isChild)
        }
    }
}

/// How far an agent's own store reaches, beyond the window the index asked for.
///
/// Depth is a different question from content, and it is the one that decides whether a number that adds two
/// agents together is a comparison at all: Claude Code deletes its transcripts after `cleanupPeriodDays`
/// while Codex keeps its rollouts indefinitely, so a "last 90 days" total was 30 days of one agent and 90 of
/// the other. Each reader already visits (or can cheaply count) the records it excludes, so this costs a
/// counter and an aggregate query rather than a second pass.
struct StoreDepth: Sendable {
    /// Records older than the window: counted while walking, never parsed.
    var outsideWindow = 0
    /// The oldest record in the store, whatever the window.
    var oldest: Date?
    /// Set when the agent's own index could not be read and the records below were built from less than it
    /// holds. The sentence names what is missing, never the path: see `SQLite.ReadFailure` for the measurement
    /// that put this here.
    var degraded: String?
    /// The database was readable but yielded no rows in the selected window while rollout file modification
    /// dates fell inside it. The fallback is partial for a different reason than a failed SQLite read.
    var windowMismatch: String?
    /// Paths whose directory listing failed. The index retains cached records only below these paths.
    var unlistedDirectories: [String] = []
    var listingIncomplete: Bool { !unlistedDirectories.isEmpty }

    mutating func note(_ date: Date?) {
        guard let date else { return }
        oldest = Swift.min(oldest ?? date, date)
    }

    mutating func listedChildren(of dir: URL, includeHidden: Bool = false) -> [URL] {
        let result = GuardedIO.listDirectory(dir, includeHidden: includeHidden)
        if result.attempt.outcome.isNoteworthy { unlistedDirectories.append(dir.path) }
        return result.urls ?? []
    }
}

// MARK: - Claude Code transcripts

enum ClaudeTranscripts {
    /// Every top-level transcript inside the window, and how far the store itself goes back.
    ///
    /// The walk lists every file either way, so the ones it steps over cost a counter — and they are the only
    /// evidence that separates "Claude Code has already deleted everything older" from "Herdway asked for less".
    static func transcriptFiles(cutoff: Date, root: URL = AgentKind.claude.homeDirectory.appending(path: "projects")) -> (files: [URL], depth: StoreDepth) {
        var out: [URL] = []
        var depth = StoreDepth()
        for proj in depth.listedChildren(of: root, includeHidden: true) where FS.isDirectory(proj) {
            for f in depth.listedChildren(of: proj) where f.pathExtension == "jsonl" {
                guard let m = FS.modificationDate(f) else { continue }
                depth.note(m)
                if m >= cutoff { out.append(f) } else { depth.outsideWindow += 1 }
            }
        }
        return (out.sorted { (FS.modificationDate($0) ?? .distantPast) > (FS.modificationDate($1) ?? .distantPast) }, depth)
    }

    /// Where a spawned run came from. Everything here is read off the path, which costs nothing; the
    /// `.meta.json` sidecar is opened only when the transcript itself is parsed.
    struct ChildContext: Sendable {
        var parentSessionId: String
        var workflowRunId: String?
    }

    /// Transcripts of the agents a session spawned: `<project>/<session>/subagents/agent-<id>.jsonl` and
    /// `<project>/<session>/subagents/workflows/wf_<run>/agent-<id>.jsonl`.
    ///
    /// Only `agent-*.jsonl` counts. Each workflow directory also holds a `journal.jsonl` of the script's own
    /// bookkeeping: it has no usage, no cwd and no sessionId, so parsing it would invent a zero-token session
    /// whose id collides with every other journal and whose project path decodes from `wf_f113947f-5f1`.
    /// `root` is the projects directory; it is a parameter so a test can drive the real walk over a fixture
    /// tree instead of asserting against a copy of this predicate that cannot fail when the predicate changes.
    ///
    /// The depth is returned with them for the same reason it is on the top-level walk: spawned runs
    /// outnumber sessions 1,565 to 376 here, and counting only the sessions made "N records older than the
    /// window" mean one population for Claude Code and another for Codex, on the one card whose purpose is
    /// comparing the two.
    static func childTranscriptFiles(cutoff: Date, root: URL = AgentKind.claude.homeDirectory.appending(path: "projects")) -> (files: [(url: URL, context: ChildContext)], depth: StoreDepth) {
        var out: [(URL, ChildContext)] = []
        var depth = StoreDepth()
        func collect(_ dir: URL, _ ctx: ChildContext) {
            for f in depth.listedChildren(of: dir) where f.pathExtension == "jsonl" && f.lastPathComponent.hasPrefix("agent-") {
                guard let m = FS.modificationDate(f) else { continue }
                depth.note(m)
                if m >= cutoff { out.append((f, ctx)) } else { depth.outsideWindow += 1 }
            }
        }
        for proj in depth.listedChildren(of: root, includeHidden: true) where FS.isDirectory(proj) {
            for session in depth.listedChildren(of: proj) where FS.isDirectory(session) {
                let subagents = session.appending(path: "subagents")
                guard FS.isDirectory(subagents) else { continue }
                let parent = session.lastPathComponent
                collect(subagents, ChildContext(parentSessionId: parent, workflowRunId: nil))
                let workflows = subagents.appending(path: "workflows")
                if FS.isDirectory(workflows) {
                    for run in depth.listedChildren(of: workflows) where FS.isDirectory(run) {
                        collect(run, ChildContext(parentSessionId: parent, workflowRunId: run.lastPathComponent))
                    }
                }
            }
        }
        return (out.sorted { (FS.modificationDate($0.0) ?? .distantPast) > (FS.modificationDate($1.0) ?? .distantPast) }, depth)
    }

    /// What Claude Code recorded next to the transcript. Path shape cannot stand in for this: every file under
    /// `workflows/` would look alike, the depth-2 runs would attach to the wrong parent, and a run that got its
    /// own git worktree would look like a project of its own.
    struct ChildMetadata: Sendable {
        var agentType: String?
        var spawnDepth: Int?
        /// Set on a run spawned by another run; names the agent, not the session directory.
        var parentAgentId: String?
        /// A run given its own git worktree works in a throwaway directory, not in a project.
        var worktreePath: String?
        /// On a `fork`: the id of the Agent `tool_use` that spawned it. Everything in the fork's transcript up to
        /// and including the record that holds it is the spawner's history, not the fork's.
        var forkToolUseId: String?
    }

    static func childMetadata(for transcript: URL) -> ChildMetadata {
        let sidecar = transcript.deletingPathExtension().appendingPathExtension("meta.json")
        guard let d = JSONC.object(at: sidecar) else { return ChildMetadata() }
        let isFork = d.bool("isFork") == true || d.string("agentType") == "fork"
        return ChildMetadata(agentType: d.string("agentType"), spawnDepth: d.int("spawnDepth"),
                             parentAgentId: d.string("parentAgentId"), worktreePath: d.string("worktreePath"),
                             forkToolUseId: isFork ? d.string("toolUseId")?.nonEmpty : nil)
    }

    /// The 1-based position of the record that spawned a fork: the assistant record holding the `tool_use` its
    /// sidecar names. Nil when the transcript does not hold it, and then nothing is treated as copied.
    ///
    /// A fork's transcript opens with its spawner's history. One spawned from a session writes a
    /// `fork-context-ref` and a copy of the one assistant turn that spawned it; one spawned by another sub-agent
    /// writes a verbatim copy of that agent's records — its prompt, its attachments, its assistant records with
    /// their `requestId`s and usage — up to the same turn. Only the first shape was recognised, so the 12 forks
    /// at depth 2 on this Mac were each charged their spawner's requests again: 54 requests and 3,498,238 tokens,
    /// every one of them also in the spawner's own transcript, and the spawner's prompt as the fork's first.
    static func forkSpawnRecord(in transcript: URL, toolUseId: String) -> Int? {
        var index = 0
        var found: Int?
        JSONL.forEachLine(at: transcript) { line in
            index += 1
            guard JSONL.string(line, topLevelKey: "type") == "assistant",
                  let raw = JSONL.rawValue(line, topLevelKey: "message"), let message = JSONL.object(raw),
                  let blocks = message["content"] as? [[String: Any]],
                  blocks.contains(where: { $0.string("type") == "tool_use" && $0.string("id") == toolUseId }) else { return true }
            found = index
            return false
        }
        return found
    }

    /// Tools whose result *is* the named file's content, so a result of theirs is a read of that file.
    /// Read is 22.6 % of this Mac's tool-result characters over 3,642 results; NotebookRead names a path the
    /// same way and has none here yet. Edit and Write name one too and are deliberately not in this set: an
    /// Edit result is a confirmation, not the file — a median 188 characters against Read's 1,802.
    static let fileContentTools: Set<String> = ["Read", "NotebookRead"]

    /// Reads the model currently configured in `~/.claude/settings.json` (e.g. `"claude-fable-5-1[1m]"`).
    /// Passed explicitly per scan pass rather than cached once per process so live edits apply and tests stay isolated.
    static func currentSettingsModel() -> String { ClaudeConfig().model ?? "" }
    /// Claude Code also writes automated content in the user role. Counts, recaps, search and attribution
    /// must all respect the origin rather than treating every untagged user record as a person's turn.
    static func isInjectedUserRecord(_ record: [String: Any]) -> Bool {
        record.bool("isMeta") == true || record.bool("isCompactSummary") == true
            || record.string("promptSource") == "system"
            || record.dict("origin")?.string("kind").map { $0 != "human" } == true
    }

    static func date(_ s: String?) -> Date? {
        QuotaReader.parseISO8601(s)
    }

    /// One billed API request, and where its records sit in the file.
    ///
    /// The span matters for the calibration and is the trap in this measurement: a single `requestId`'s
    /// assistant records are interleaved with the user `tool_result` records of its own agentic loop, so a
    /// request is a set of records, not a contiguous run. Grouping by consecutive runs of the same id splits
    /// one request into several that all report the same context, which yields a negative cost for 30 % of
    /// pairs and a nonsensical 1.57 characters per token. Grouping by id across the whole file — which is what
    /// `requests` has always done — makes the spans non-overlapping, and the gap between two spans is the only
    /// place new input can arrive.
    struct RequestUsage {
        var usage: TokenUsage
        var model: String
        var context: Int
        var firstRecord = 0
        /// The reasoning-effort level Claude Code stamped on this request's records, when it stamped one.
        /// Held per request rather than per record so a request with forty assistant records counts once.
        var effort: String? = nil
        /// True once one of the request's records carried a `stop_reason`, which only the record written after
        /// the response ended does — and only that record's `output_tokens` is the final count. The records
        /// written while it streamed carry a placeholder of 1–20. Sub-agent transcripts from 2.1.241 and
        /// 2.1.257 often never wrote the final one: 2,473 of 4,966 requests and 7,739 of 10,004 here, against 13
        /// of 43,628 in top-level transcripts, and 50 sub-agent files have no finished request at all.
        var finished = false
        /// What the request's own `usage` says it ran as — fast, in a priced tier, held to US-only inference (T103).
        /// Per request for the same reason as `effort`, and because only the final record names a `speed`.
        var tier = RequestTier()
    }

    /// A record that joins the conversation carries a `parentUuid`; Claude Code's own bookkeeping — the title,
    /// the mode, the last prompt, file-history snapshots, queue operations — carries none, and nothing in it
    /// reaches the model. Over this Mac's 354,000 records the split is exact: every `user`, `assistant`,
    /// `attachment` and `system` record has one, and none of the eighteen other types do. Structural rather
    /// than a list of names, because the names keep changing: `bridge-session` first appears in this Mac's
    /// transcripts on 2026-08-27 and is in 207 of its 309 top-level ones now.
    static func joinsConversation(_ line: Data) -> Bool {
        JSONL.contains(line, parentUuidNeedle) && JSONL.rawValue(line, topLevelKey: "parentUuid") != nil
    }
    private static let parentUuidNeedle = Array("\"parentUuid\"".utf8)
    /// The record keys the record plan reads (RECORD_PLAN T90), tested for before anything is parsed.
    static let permissionModeNeedle = Array("\"permissionMode\"".utf8)
    static let permissionDecisionNeedle = Array("\"permissionDecision\"".utf8)
    static let toolDenialKindNeedle = Array("\"toolDenialKind\"".utf8)
    /// A copied branch record identifies the original message in its envelope. Tool inputs may contain
    /// examples with the same keys; those are the current request's data, not inherited history.
    static func isCopiedBranchRecord(_ line: Data) -> Bool {
        copiedBranchMetadata(line) != nil
    }
    private static func copiedBranchMetadata(_ line: Data) -> [String: Any]? {
        guard JSONL.contains(line, forkedFromNeedle),
              let raw = JSONL.rawValue(line, topLevelKey: "forkedFrom"), let origin = JSONL.object(raw) else { return nil }
        // Older records may not carry both provenance ids. Preserve the existing treatment of any
        // nonempty provenance object while requiring that it belongs to this record, not its contents.
        return origin.isEmpty ? nil : origin
    }
    private static let forkedFromNeedle = Array("\"forkedFrom\"".utf8)

    /// Attachments that are in front of the model for one request and replaced by the next, so they add
    /// nothing to the context from one request to the next. Measured on this Mac over pairs whose only other
    /// new input was a tool result under 20 characters: a gap that also held a `total_tokens_reminder` grew a
    /// median 2 tokens beyond the result's own framing (1,846 pairs), `batching_reminder_sent` 2 (70) — the same
    /// as a gap that held nothing else — where `silent_turn_reminder` grew 31, `environment` 96,
    /// `queued_command` 369 and `edited_text_file` 3,289. 292 of this Mac's 309 top-level transcripts, 2.1.235
    /// to 2.1.272, write a `total_tokens_reminder` after their tool results.
    static func isTransientAttachment(_ line: Data) -> Bool {
        guard JSONL.string(line, topLevelKey: "type") == "attachment",
              let attachment = JSONL.rawValue(line, topLevelKey: "attachment"),
              let kind = JSONL.string(attachment, topLevelKey: "type") else { return false }
        return kind == "total_tokens_reminder" || kind == "batching_reminder_sent"
    }

    /// A record in the gap between two requests, for the calibration's "only new input" test.
    private struct GapRecord {
        var index: Int
        /// nil unless the record is a user message carrying exactly one text-only `tool_result` block.
        var tool: String?
        var chars: Int
        /// The tools a ToolSearch result loaded, when every block of the record is a `tool_result` holding
        /// nothing but `tool_reference` blocks. nil for any other record.
        var references: [String]? = nil
    }

    /// `timeline`, when given, gathers everything `RequestTimeline.build` needs from the same walk. Every
    /// hook it drives is guarded, so an index pass — which passes nil — pays for none of it.
    static func parse(_ url: URL, child: ChildContext? = nil, timeline: TimelineCollector? = nil, settingsModel: String? = nil) -> SessionRecord? {
        parseWithReadStatus(url, child: child, timeline: timeline, settingsModel: settingsModel).record
    }

    /// An empty but successfully read file and a file that refused the read both yield no record. The
    /// indexer needs that distinction before it decides whether a cached measurement is still worth keeping.
    static func parseWithReadStatus(_ url: URL, child: ChildContext? = nil,
                                    timeline: TimelineCollector? = nil,
                                    settingsModel: String? = nil) -> (record: SessionRecord?, readFailed: Bool) {
        var memoryActivity = MemoryActivityReader()
        var sessionId = url.deletingPathExtension().lastPathComponent
        var cwd: String? = nil
        var title = ""
        var firstPrompt = ""
        var firstPromptCharacters: Int?
        var started: Date? = nil, ended: Date? = nil
        var models: [String: Int] = [:]
        var requests: [String: RequestUsage] = [:]
        var requestOrder: [String] = []
        var usageObserved: Set<UsageAvailability.Counter>?
        var toolCalls: [String: Int] = [:]
        var toolUseNames: [String: String] = [:]
        /// tool_use id -> the file the model named in `input.file_path` / `input.notebook_path`. Kept for the
        /// tools whose result is that file's own content, and as the Reveal target of a timeline part.
        var toolUsePaths: [String: String] = [:]
        /// tool_use id -> how many edits a MultiEdit's input listed, until its result arrives (T98).
        var multiEditCounts: [String: Int] = [:]
        var fileReads: [String: FileReadTally] = [:]
        var toolResultChars: [String: Int] = [:]
        var toolResultCount: [String: Int] = [:]
        var toolResultMaxChars: [String: Int] = [:]
        var toolErrors: [String: Int] = [:], toolTimeouts: [String: Int] = [:]
        var toolResultImages: [String: Int] = [:], toolResultImageTokens: [String: Int] = [:]
        var imagesWithoutDimensions = 0
        // Every record's position in the file, and what the user-side ones carried, so the calibration below
        // can ask what — if anything — arrived between two requests.
        var recordIndex = 0
        var gapRecords: [GapRecord] = []
        var skills: [String: Int] = [:], agents: [String: Int] = [:], commands: [String: Int] = [:]
        // `attributionSkill` is stamped on every assistant turn a skill produced, so a run of identical
        // values is one invocation; counted separately and merged with the Skill tool calls below.
        var attributionRuns: [String: Int] = [:]
        var lastAttribution: String? = nil
        var userMessages = 0
        var version: String? = nil, branch: String? = nil
        // Claude Code's own published total for the session; see SessionRecord.vendorCostUSD.
        var vendorCost: Double? = nil
        var vendorUsage: TokenUsage? = nil
        // What the agent recorded about how the session went (RECORD_PLAN T89–T95): kinds, counts and line offsets only.
        var record = RecordedOutcomes()
        var isSidechainFile = url.lastPathComponent.hasPrefix("agent-") || child != nil
        var lines = 0
        // Records `/branch` copied in from the session it branched from, and when the newest of them was written.
        var branchedFrom: SessionOrigin?
        var copiedRecords = 0
        var copiedUntil: Date? = nil
        // Whether the last thing read was a `fork-context-ref` and no user record has followed it yet.
        var forkContextOpen = false
        // A child transcript stamps the PARENT's uuid in every record's `sessionId`, so the agent id from the
        // filename is what identifies the run; prefixing it with the parent keeps ids unique across sessions.
        let agentId = sessionId
        if let child { sessionId = "\(child.parentSessionId):\(agentId)" }
        // A child's own records name the parent directory's session, so the encoded folder is only a fallback
        // for top-level files. Read before the walk: a fork's sidecar says where its copied history ends.
        let meta = child == nil ? ChildMetadata() : childMetadata(for: url)
        let copiedThrough = meta.forkToolUseId.flatMap { forkSpawnRecord(in: url, toolUseId: $0) } ?? 0

        let readComplete = JSONL.forEachLine(at: url) { line in
            lines += 1
            recordIndex += 1
            // Record kinds belong to the envelope. A raw substring both rejects valid JSON whitespace
            // and mistakes tool inputs or attachment examples for billed requests.
            let kind = JSONL.string(line, topLevelKey: "type")
            // A fork's copy of its spawner's history (`forkSpawnRecord`): the spawner's transcript holds these
            // records and is charged for them. As with a `/branch` copy below, only the project and the build are
            // read from it — and the tool_use ids, so the "Fork started" result that answers the copy stays labelled.
            if recordIndex <= copiedThrough {
                guard kind == "assistant" || cwd == nil || version == nil, let d = JSONL.object(line) else { return true }
                if cwd == nil { cwd = d.string("cwd") }
                if version == nil { version = d.string("version") }
                if branch == nil { branch = d.string("gitBranch") }
                for b in ((d["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? [] where b.string("type") == "tool_use" {
                    if let id = b.string("id") { toolUseNames[id] = b.string("name") ?? "?" }
                }
                return true
            }
            // History another session already spent. `/branch` starts its transcript with a copy of every
            // record of the conversation it branched from — `{...record, sessionId: <branch>, forkedFrom:
            // {sessionId, messageUuid}}` in Claude Code 2.1.280 — and the copy keeps each record's `requestId`,
            // `usage` and `timestamp`. Read as the branch's own, it charged the source session's whole spend a
            // second time, its tool output and turns with it, and dated the branch to the source's first message.
            // Only the project and the build are read from it; everything the session did starts after it.
            if let origin = Self.copiedBranchMetadata(line) {
                // The last copied message names the branch point. A nested branch can carry older
                // origins earlier in the prefix; keep the final valid origin, never a tool-input example.
                if let id = origin.string("sessionId")?.nonEmpty, id != sessionId {
                    branchedFrom = SessionOrigin(agent: .claude, sessionID: id, messageID: origin.string("messageUuid")?.nonEmpty)
                }
                copiedRecords += 1
                if let ts = timestamp(in: line) { copiedUntil = max(copiedUntil ?? ts, ts) }
                if cwd == nil || version == nil, let d = JSONL.object(line) {
                    if cwd == nil { cwd = d.string("cwd") }
                    if version == nil { version = d.string("version") }
                    if branch == nil { branch = d.string("gitBranch") }
                }
                return true
            }
            memoryActivity.consume(line, agent: .claude)
            // The mode the session ran in: on `permission-mode` bookkeeping records and on prompts.
            if JSONL.contains(line, Self.permissionModeNeedle) { record.notePermissionMode(line) }
            let isAssistant = kind == "assistant"
            let isUser = kind == "user"
            if isUser { forkContextOpen = false }
            if !isAssistant && !isUser {
                // A record in the conversation that is neither an assistant nor a user message still occupies a
                // position, and a gap that contains one is not a gap that contained only a tool result: an
                // attachment record (a skill listing at ~7 KB, an edited file at ~9 KB) is real content sent to
                // the model. Bookkeeping is not in the conversation, and a transient attachment adds nothing
                // from one request to the next. Counting either as content disqualified almost every pair in the
                // top-level transcripts from 2.1.235 on, which leave a `total_tokens_reminder` after their tool
                // results — so once Claude Code's retention deleted the older transcripts, the calibration was
                // fitted on sub-agent pairs alone.
                if Self.joinsConversation(line), !Self.isTransientAttachment(line) {
                    gapRecords.append(GapRecord(index: recordIndex, tool: nil, chars: 0))
                }
                // Attachments, `system` notes and the compaction boundary. Attachments alone are 6,956 of the
                // 34,234 records in a 40-transcript sample here and carry 4,361,492 tokens, so the line is
                // opened for them only when a split is being built.
                timeline?.otherRecord(index: recordIndex, line: line)
                if kind == "fork-context-ref" { forkContextOpen = true }
                else if kind == "ai-title", let d = JSONL.object(line), let t = d.string("aiTitle") { title = t }
                else if kind == "summary", let d = JSONL.object(line), let t = d.string("summary"), title.isEmpty { title = t }
                else if kind == "cost-state", let d = JSONL.object(line), let c = d.double("totalCostUSD") {
                    // The record is rewritten as the session grows, so the last one wins — and a total no bill can
                    // be is no total. `JSONSerialization` reads `-1e400` as −∞, which `JSONEncoder` refuses: one such
                    // record made `encodeCache` give up on the whole index, so no scan's work was saved again.
                    vendorCost = c.isFinite && c >= 0 ? c : nil
                    var u = TokenUsage()
                    for (_, v) in (d["modelUsage"] as? [String: [String: Any]]) ?? [:] {
                        u += TokenUsage(input: TokenUsage.count(v.int("inputTokens")), output: TokenUsage.count(v.int("outputTokens")),
                                        cacheRead: TokenUsage.count(v.int("cacheReadInputTokens")), cacheWrite5m: TokenUsage.count(v.int("cacheCreationInputTokens")),
                                        cacheWrite1h: 0, reasoning: TokenUsage.count(v.int("thinkingTokens")))
                    }
                    vendorUsage = u.total > 0 ? u : nil
                    record.noteCostState(d)
                }
                // A compaction, Claude Code's own continue-at-reset, and the tool definitions its requests deferred.
                // All rare beside the attachments that pass through here, so each is tested for before it is parsed.
                else if JSONL.contains(line, "\"compact_boundary\""), let d = JSONL.object(line), let c = Compaction.claude(d, line: recordIndex) {
                    record.compactions.append(c)
                }
                else if JSONL.contains(line, "\"informational\""), let d = JSONL.object(line), d.string("subtype") == "informational",
                        let step = TurnEnding.claudeAutoContinue(d.string("content") ?? "") {
                    record.noteAutoContinue(step, content: d.string("content") ?? "", at: date(d.string("timestamp")), line: recordIndex)
                }
                else if JSONL.contains(line, "\"deferred_tools_"), record.wantsDeferredTools, let d = JSONL.object(line) {
                    record.noteDeferredTools(d)
                }
                return true
            }
            // Tool results: attribute what the model actually received.
            //
            // The size of a result is the `tool_result` block's own content, not the size of the line. Claude
            // Code repeats the payload under the line's top-level `toolUseResult` — the whole file for Read,
            // Edit and Write, the whole base64 for a screenshot — so charging the line to the tool counted the
            // copy as well as the original and turned every image into tens of thousands of phantom characters.
            // Only `message` is parsed here; `toolUseResult` is opened solely to read an image's dimensions.
            if isUser, JSONL.contains(line, "\"tool_use_id\""),
               let raw = JSONL.rawValue(line, topLevelKey: "message"), let msg = JSONL.object(raw),
               let blocks = msg["content"] as? [[String: Any]],
               blocks.contains(where: { $0.string("type") == "tool_result" }) {
                let resultAt = timestamp(in: line)
                if let ts = resultAt { started = min(started ?? ts, ts); ended = max(ended ?? ts, ts) }
                // What an edit tool did (T98), from the line's `toolUseResult`: opened only for a result of one of
                // those tools, once, and only its few short members — never the file it repeats.
                var editResult: ClaudeEdits.Result? = nil
                var editResultRead = false
                var editResultGiven = false
                let resultBlockCount = blocks.reduce(0) { $0 + ($1.string("type") == "tool_result" ? 1 : 0) }
                // Who allowed the calls these results answer (Claude Code 2.1.294 on): a top-level `permissionDecision`
                // beside `toolUseResult`. Its own few bytes are parsed, not the line, which can hold a whole file.
                if JSONL.contains(line, Self.permissionDecisionNeedle),
                   let decision = JSONL.rawValue(line, topLevelKey: "permissionDecision").flatMap(JSONL.object).flatMap(PermissionSource.init) {
                    record.noteDecision(decision, toolUses: blocks.compactMap { $0.string("type") == "tool_result" ? $0.string("tool_use_id") : nil })
                }
                if JSONL.contains(line, Self.toolDenialKindNeedle) { record.noteDenialKind(line) }
                var imageOwners: [(name: String, size: (width: Int, height: Int)?, block: Int)] = []
                // One entry per `tool_result` block: the tool, what it returned, and the file the model asked
                // for. Kept per block rather than per record so an image's tokens land on the result that
                // carried it, and so a file's characters are charged to the path that produced them.
                var resultBlocks: [(name: String, chars: Int, path: String?, imageTokens: Int, references: [String])] = []
                // What this record contributes to the calibration: exactly one text-only tool result, or
                // nothing. `pureText` goes false for an image, a `tool_reference`, a sibling non-result block, or a second result block.
                var calibrationTool: String? = nil
                var calibrationChars = 0
                // Whether the record is a ToolSearch load and nothing else, for the definition calibration: every
                // block a `tool_result` whose content is only `tool_reference` blocks. A sibling text block
                // ("Tool loaded.", beside 9 of this Mac's 284 loads) or any other content disqualifies it.
                var referencesOnly = blocks.allSatisfy { $0.string("type") == "tool_result" }
                var pureText = referencesOnly
                for b in blocks where b.string("type") == "tool_result" {
                    let useID = b.string("tool_use_id")
                    let name = useID.flatMap { toolUseNames[$0] } ?? "unknown"
                    // Workflow subagents terminate by returning their requested output schema.
                    // The tool call can fail; Claude's acknowledgement is the completion record.
                    if child?.workflowRunId != nil, name == "StructuredOutput", b.bool("is_error") != true,
                       b.string("content") == "Structured output provided successfully" {
                        record.finishedEnding = TurnEnding(kind: .finished, at: resultAt, record: recordIndex,
                                                           turnStartedAt: record.lastTurnStartedAt ?? record.lastPromptAt)
                    }
                    let path = useID.flatMap { toolUsePaths[$0] }
                    let ordinal = resultBlocks.count
                    var text = 0
                    var references: [String] = []
                    if let s = b["content"] as? String { text = s.count; referencesOnly = false }
                    else if let parts = b["content"] as? [[String: Any]] {
                        for p in parts {
                            if p.string("type") == "tool_reference", let referenced = p.string("tool_name") {
                                references.append(referenced)
                            } else {
                                referencesOnly = false
                            }
                            guard p.string("type") == "image" else {
                                if p.string("type") != "text" { pureText = false }
                                text += (p.string("text") ?? "").count; continue
                            }
                            pureText = false
                            // The image's own header says what was sent. A tool_reference block (ToolSearch)
                            // carries no text and no image; the definition it loads is sized from `references`.
                            let data = p.dict("source")?.string("data")
                            imageOwners.append((name, data.flatMap { TokenEstimator.imageDimensions(base64: $0) }, ordinal))
                        }
                    } else {
                        referencesOnly = false
                    }
                    if references.isEmpty { referencesOnly = false }
                    if text > 0 {
                        toolResultChars[name, default: 0] += text
                        toolResultCount[name, default: 0] += 1
                        toolResultMaxChars[name] = Swift.max(toolResultMaxChars[name] ?? 0, text)
                    }
                    resultBlocks.append((name: name, chars: text, path: path, imageTokens: 0, references: references))
                    if calibrationTool == nil { calibrationTool = name; calibrationChars = text } else { pureText = false }
                    if ClaudeEdits.tools.contains(name) {
                        if !editResultRead { editResult = ClaudeEdits.result(inLine: line); editResultRead = true }
                        // A line holds one `toolUseResult`: this block's when it is the line's only result (all 3,601
                        // edit results here), or when it names the file this call asked for — and then the first such
                        // block's alone: two calls on one file would otherwise both be booked with the one record's lines.
                        let named = resultBlockCount == 1 || (path != nil && !editResultGiven && ClaudeEdits.filePath(editResult) == path)
                        let own = named ? editResult : nil
                        if named { editResultGiven = true }
                        // A relative path — the tool asks for an absolute one, and all here are — is relative to the
                        // folder this record names, which a session that changed folders no longer shares with its first.
                        // The path that is booked is the record's own `filePath` where it has one, the asked path
                        // otherwise: either may be the relative one. A record whose own folder is not absolute
                        // leaves the session's in place.
                        var folder = cwd
                        let booked = ClaudeEdits.filePath(own)?.nonEmpty ?? path
                        if let booked, !booked.hasPrefix("/"),
                           let own = JSONL.rawValue(line, topLevelKey: "cwd").flatMap({ (try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed])) as? String }),
                           own.hasPrefix("/") {
                            folder = own
                        }
                        record.noteClaudeEdit(tool: name, path: path, result: own, isError: b.bool("is_error") == true,
                                              inputEdits: useID.flatMap { multiEditCounts.removeValue(forKey: $0) } ?? 1,
                                              cwd: folder, project: cwd, at: resultAt, line: recordIndex)
                    }
                    // `is_error` is set by Claude Code on results the tool rejected or that failed (MCP errors,
                    // timeouts, non-zero exits). Reading it off the block replaces a second full parse of the line.
                    guard b.bool("is_error") == true else { continue }
                    toolErrors[name, default: 0] += 1
                    let t = (b["content"] as? String) ?? ((b["content"] as? [[String: Any]])?.compactMap { $0.string("text") }.joined(separator: "\n") ?? "")
                    let lower = t.lowercased()
                    if lower.contains("timed out") || lower.contains("timeout") { toolTimeouts[name, default: 0] += 1 }
                    if PermissionTally.isDenial(t) { record.permissions.denialResults += 1 }
                }
                gapRecords.append(GapRecord(index: recordIndex,
                                            tool: pureText && imageOwners.isEmpty && calibrationChars > 0 ? calibrationTool : nil,
                                            chars: calibrationChars,
                                            references: referencesOnly && !resultBlocks.isEmpty ? resultBlocks.flatMap(\.references) : nil))
                if !imageOwners.isEmpty {
                    // Claude Code also records the size it downscaled to, but only in a top-level transcript, and
                    // only for a Read. It is the fallback for an encoding whose header Herdway cannot read.
                    var recorded: [(w: Int, h: Int)] = []
                    if imageOwners.contains(where: { $0.size == nil }), let tur = JSONL.rawValue(line, topLevelKey: "toolUseResult") {
                        for d in JSONL.rawValues(tur, key: "dimensions") {
                            guard let o = JSONL.object(d) else { continue }
                            let w = o.int("displayWidth") ?? o.int("originalWidth") ?? 0
                            let h = o.int("displayHeight") ?? o.int("originalHeight") ?? 0
                            if w > 0, h > 0 { recorded.append((w, h)) }
                        }
                    }
                    // Positional pairing only holds when the line recorded one size per image; otherwise there is no
                    // way to tell which size belongs to which block, and a stated fallback beats a wrong pairing.
                    let alignedRecord = recorded.count == imageOwners.count
                    for (i, img) in imageOwners.enumerated() {
                        toolResultImages[img.name, default: 0] += 1
                        let size = img.size ?? (alignedRecord ? (recorded[i].w, recorded[i].h) : nil)
                        let tokens: Int
                        if let size {
                            tokens = TokenEstimator.imageTokens(width: size.width, height: size.height)
                        } else {
                            tokens = TokenEstimator.imageTokensWhenUnknown
                            imagesWithoutDimensions += 1
                        }
                        toolResultImageTokens[img.name, default: 0] += tokens
                        if img.block < resultBlocks.count { resultBlocks[img.block].imageTokens += tokens }
                    }
                }
                // What each file cost this session, by the path the model asked for, and the same results as
                // the timeline's parts.
                //
                // Only the tools whose result *is* the file's content. An Edit or a Write names a path too,
                // but its result is a confirmation — a median 188 characters against Read's 1,802 — and
                // counting those as reads turned this Mac's most re-read plan document from 18 reads into 115,
                // which is the number the re-read finding states.
                for r in resultBlocks {
                    if let p = r.path, Self.fileContentTools.contains(r.name) {
                        fileReads[p, default: FileReadTally()] += FileReadTally(reads: 1, chars: r.chars, imageTokens: r.imageTokens)
                    }
                    timeline?.toolResult(index: recordIndex, tool: r.name, chars: r.chars, imageTokens: r.imageTokens, path: r.path,
                                         references: r.references)
                }
                return true
            }
            guard let d = JSONL.object(line) else { return true }
            if cwd == nil, let c = d.string("cwd") { cwd = c }
            if version == nil { version = d.string("version") }
            if branch == nil { branch = d.string("gitBranch") }
            // A `fork` sub-agent's transcript opens with `{"type":"fork-context-ref",…}` — the parent's history is
            // referenced, not copied — and then one verbatim copy of the assistant turn that spawned it: the
            // parent's `requestId` and message id, its whole `input_tokens` and `cache_read_input_tokens`, and a
            // streaming placeholder for `output_tokens`. Read as the fork's own it charged the parent's request
            // to the fork and, through the roll-up, to the parent again: 46 of the 52 forks on this Mac repeat a
            // request their parent's transcript holds, and six forks from one parent message repeat it six times.
            // Only the tool_use ids are kept, so the "Fork started" result that answers the copy stays labelled.
            if isAssistant, forkContextOpen, let blocks = (d["message"] as? [String: Any])?["content"] as? [[String: Any]],
               blocks.contains(where: { $0.string("type") == "tool_use" && ($0.string("name") == "Agent" || $0.string("name") == "Task") }) {
                for b in blocks where b.string("type") == "tool_use" {
                    if let id = b.string("id") { toolUseNames[id] = b.string("name") ?? "?" }
                }
                return true
            }
            // A child's records carry the parent's sessionId; only a top-level file may adopt it.
            if child == nil, let sid = d.string("sessionId"), sessionId.hasPrefix("agent-") == false { sessionId = sid }
            if d.bool("isSidechain") == true && lines < 3 { isSidechainFile = true }
            // Two user records are written with nobody at work: the summary of an idle session's compaction, and
            // a background task's notice as the session is quit. Neither ends the session later. Each moved a
            // work note's `last_record` (making an idle note read "ended 2 min ago" after ten idle hours), and with it
            // the note's age, its order and whether `pickup` takes it for the reader's own. A reply that follows
            // either one still moves the end.
            if let ts = date(d.string("timestamp")) {
                started = min(started ?? ts, ts)
                if !(isUser && (d.bool("isCompactSummary") == true || d.dict("origin")?.string("kind") == "task-notification")) {
                    ended = max(ended ?? ts, ts)
                }
            }
            guard let message = d["message"] as? [String: Any] else { return true }
            if isAssistant {
                // A turn that ended on an API error: the agent's kind, the family of its sentence, a limit's reset. Not every
                // such record ends its turn — after a lost connection Claude Code may go on — so a reply that follows one
                // with nothing a turn starts from between takes the ending back (`RecordedOutcomes.noteClaudeAPIError`).
                if d.bool("isApiErrorMessage") == true {
                    record.noteClaudeAPIError(TurnEnding.claudeAPIError(d, text: TranscriptRecords.claudeText(d), line: recordIndex))
                } else if message.string("model") != "<synthetic>" {
                    record.noteClaudeReply(line: recordIndex)
                    if message.string("stop_reason") == "end_turn" {
                        record.finishedEnding = TurnEnding(kind: .finished, at: date(d.string("timestamp")), record: recordIndex,
                                                           turnStartedAt: record.lastTurnStartedAt ?? record.lastPromptAt)
                    }
                }
                let model = message.string("model") ?? "unknown"
                if model != "<synthetic>" { models[model, default: 0] += 1 }
                if let u = message["usage"] as? [String: Any] {
                    if record.wantsDeferredTools { record.noteRequest() }
                    var counters = Set<UsageAvailability.Counter>()
                    if u.int("input_tokens") != nil { counters.insert(.input) }
                    if u.int("output_tokens") != nil { counters.insert(.output) }
                    if u.int("cache_read_input_tokens") != nil { counters.insert(.cacheRead) }
                    if u.int("cache_creation_input_tokens") != nil { counters.insert(.cacheWrite) }
                    if u.dict("output_tokens_details")?.int("thinking_tokens") != nil { counters.insert(.reasoning) }
                    usageObserved = usageObserved.map { $0.intersection(counters) } ?? counters
                    let cc = u.dict("cache_creation")
                    // Every count bounded as it is read: see `TokenUsage.count`.
                    let oneHour = TokenUsage.count(cc?.int("ephemeral_1h_input_tokens"))
                    let totalCreate = TokenUsage.count(u.int("cache_creation_input_tokens"))
                    let usage = TokenUsage(input: TokenUsage.count(u.int("input_tokens")), output: TokenUsage.count(u.int("output_tokens")), cacheRead: TokenUsage.count(u.int("cache_read_input_tokens")),
                                           cacheWrite5m: max(0, totalCreate - oneHour), cacheWrite1h: oneHour,
                                           reasoning: TokenUsage.count(u.dict("output_tokens_details")?.int("thinking_tokens")))
                    let key = d.string("requestId") ?? message.string("id") ?? UUID().uuidString
                    let ctx = usage.input + usage.cacheRead + usage.cacheWrite
                    // The level in force for this request. It is a top-level field on the assistant record,
                    // not part of `message`, and it is the only reliable account of the level: `settings.json`
                    // said `xhigh` while 75 % of this Mac's requests ran at `max`.
                    let effort = d.string("effort")?.nonEmpty
                    let stopped = message["stop_reason"] is String
                    // The tier this record names for its request: `speed`, `service_tier`, `inference_geo` (T103).
                    let tier = RequestTier(usage: u)
                    if var existing = requests[key] {
                        // Only the usage is replaced, and only by a record that reports at least as much
                        // output. In the newer sub-agent format the non-final records carry a streaming
                        // placeholder (6 tokens) and only the last one carries the total; in the older format
                        // every record carries the final value. `firstRecord` never moves.
                        if usage.output >= existing.usage.output {
                            existing.usage = usage; existing.model = model; existing.context = ctx
                        }
                        if existing.effort == nil { existing.effort = effort }
                        if stopped { existing.finished = true }
                        existing.tier.note(tier)
                        requests[key] = existing
                    } else {
                        requests[key] = RequestUsage(usage: usage, model: model, context: ctx, firstRecord: recordIndex, effort: effort, finished: stopped, tier: tier)
                        requestOrder.append(key)
                    }
                    // The split needs the thinking counter's absence, which `TokenUsage.reasoning` cannot
                    // carry: it stores 0 for both "no reasoning" and "this build did not count it", and the
                    // two are different sentences — 0 of this Mac's 14,462 requests on 2.1.224 and 2.1.227
                    // carry the counter at all, against all but 11 of the 35,400 on 2.1.235 and later.
                    timeline?.assistant(index: recordIndex, key: key, at: date(d.string("timestamp")), context: ctx,
                                        output: usage.output, thinking: u.dict("output_tokens_details")?.int("thinking_tokens").map { TokenUsage.count($0) },
                                        model: model, effort: effort)
                }
                if let skill = d.string("attributionSkill") {
                    if skill != lastAttribution { attributionRuns[skill, default: 0] += 1 }
                    lastAttribution = skill
                } else {
                    lastAttribution = nil
                }
                var textChars = 0, toolUseChars = 0
                for block in (message["content"] as? [[String: Any]]) ?? [] {
                    guard block.string("type") == "tool_use" else {
                        // Only for the split, and only when one is being built: the vendor publishes one
                        // `output_tokens` for the whole record, and the share the text blocks and the
                        // tool_use inputs wrote is the only thing that says how to divide it for display.
                        if timeline != nil, block.string("type") == "text" { textChars += (block.string("text") ?? "").count }
                        continue
                    }
                    let name = block.string("name") ?? "?"
                    toolCalls[name, default: 0] += 1
                    let input = block.dict("input") ?? [:]
                    if let id = block.string("id") {
                        toolUseNames[id] = name
                        // The file the model asked this tool for. Read, Edit and Write use `file_path`, the
                        // notebook tools `notebook_path`; a tool that names neither simply has no path.
                        if let p = input.string("file_path") ?? input.string("notebook_path") { toolUsePaths[id] = p }
                        if name == "MultiEdit", let list = input["edits"] as? [Any] { multiEditCounts[id] = list.count }
                    }
                    // `isValidJSONObject` first: an input holding `-1e999` parses to minus infinity, and writing that
                    // back raises an Objective-C exception that `try?` does not catch.
                    if timeline != nil, JSONSerialization.isValidJSONObject(input),
                       let encoded = try? JSONSerialization.data(withJSONObject: input, options: []) { toolUseChars += encoded.count }
                    if name == "Skill", let s = input.string("skill") ?? input.string("name") { skills[s, default: 0] += 1 }
                    if name == "Agent" || name == "Task", let t = input.string("subagent_type") { agents[t, default: 0] += 1 }
                    // What it asked a shell to run (T91), placed against the folder it ran in.
                    if name == "Bash", let command = input.string("command") {
                        record.noteCommand(command, toolUse: block.string("id"), cwd: d.string("cwd") ?? cwd, project: cwd,
                                           at: date(d.string("timestamp")), line: recordIndex)
                    }
                }
                // Only a record that opened a request may add to one. 0 of 17,001 assistant records in a
                // 60-transcript sample here carry no `usage` block, but one that did would otherwise charge
                // its characters to whichever request came before it.
                if message["usage"] is [String: Any], textChars + toolUseChars > 0 {
                    timeline?.assistantChars(text: textChars, toolUse: toolUseChars)
                }
            } else {
                // A human turn, a queued message, an interrupt, a meta record: each occupies a position in the
                // gap between two requests, and a gap holding one is not "only a tool result". Without this
                // entry the user's own text was charged to the tool that ran just before it.
                gapRecords.append(GapRecord(index: recordIndex, tool: nil, chars: 0))
                // Any of them is also what the next reply answers: an API error before it ended its turn (T89).
                record.noteClaudeInput()
                // The timeline counts everything sent to the model, including a skill's injected
                // body. A session's prompts count only the request that launched it.
                let injected = Self.isInjectedUserRecord(d)
                if injected && timeline == nil { return true }
                let text = TranscriptRecords.claudeText(d)
                timeline?.userText(index: recordIndex, text: text, isMeta: injected)
                if injected { return true }
                if let command = TranscriptRecords.claudeCommandName(text) { commands[command, default: 0] += 1 }
                if let ending = TurnEnding.claudeInterruption(text: text, at: date(d.string("timestamp")), line: recordIndex) {
                    record.endings.append(ending)
                }
                guard let prompt = RecapReader.promptText(text) else { return true }
                userMessages += 1
                record.lastPromptAt = date(d.string("timestamp"))
                record.lastTurnStartedAt = record.lastPromptAt
                if firstPrompt.isEmpty { firstPrompt = String(prompt.prefix(300)); firstPromptCharacters = prompt.count }
            }
            return true
        }
        guard lines > 0 else { return (nil, !readComplete) }
        // A branch that has done nothing yet is dated where it branched, not left without a date.
        if started == nil, let copiedUntil { started = copiedUntil; ended = copiedUntil }
        for (name, runs) in attributionRuns { skills[name] = max(skills[name] ?? 0, runs) }
        var usage = TokenUsage()
        var cost = 0.0
        var priced = true
        var tiers = RequestTierTally()
        for k in requestOrder {
            guard let r = requests[k] else { continue }
            usage += r.usage
            // Each request at the tier its own `usage` says it ran in (T103). A request at standard speed, outside the
            // batch tier and not held to US-only inference costs exactly what it did before the tiers were read.
            let c = r.tier.cost(model: r.model, usage: r.usage)
            tiers.count(r.tier, model: r.model, tokens: r.usage.total, priced: c != nil)
            if let c { cost += c }
            // Requests that burned no tokens (Claude Code's `<synthetic>` error messages) cannot make a
            // session unpriced; anything that did burn tokens on an unknown model must show n/a, not a guess.
            else if r.usage.total > 0 { priced = false }
        }
        // ---- Tool-result token calibration ----
        //
        // Two consecutive requests whose gap holds exactly one record, and that record is a single text-only
        // tool result: the tokens the result cost is the second request's context minus the first's, minus
        // what the first request itself produced. Anything else in the gap — an attachment, a human turn, a
        // second result, an image — disqualifies the pair rather than being guessed at.
        //
        // Only results of at least 400 characters are used. Below that the ~30-token framing constant is most
        // of the cost and the ratio it implies is not about content at all.
        //
        // And only after a request whose final record was written (`RequestUsage.finished`). Without it the
        // subtracted output is a streaming placeholder, the request's real output is charged to the result, and
        // the ratio reads low: sub-agent pairs gave Bash 1.81 characters per token with them and 2.25 without,
        // against 2.31 for top-level pairs, which almost never lack it.
        //
        // The same test sizes a ToolSearch load: a gap whose one record is a result made only of
        // `tool_reference` blocks naming one tool costs that tool's definition, framing included. A load naming
        // several tools is not split between them here; `ToolTokenCalibration.definitions(for:)` sizes it from
        // the single-tool loads, and the multi-tool ones are what that rule was checked against.
        var calibration: [String: ToolCalibrationSample] = [:]
        var definitionLoads: [String: [Int]] = [:]
        if requestOrder.count > 1 {
            // Requests that read no context — `<synthetic>` error messages, zero usage — are no side of a delta: after one,
            // the next request's whole context was the cost of the one result between them.
            let ordered = requestOrder.compactMap { requests[$0] }.filter { $0.context > 0 }.sorted { $0.firstRecord < $1.firstRecord }
            let gapsByIndex = gapRecords.sorted { $0.index < $1.index }
            var cursor = 0
            for i in 1..<ordered.count {
                let previous = ordered[i - 1], next = ordered[i]
                // From the previous request's FIRST record, not its last. A request whose own loop consumed
                // tool results carries them inside its span, and the growth they caused lands in this delta
                // as well — so a pair is only clean when nothing but the one result sits between the two
                // requests' starting points.
                while cursor < gapsByIndex.count, gapsByIndex[cursor].index <= previous.firstRecord { cursor += 1 }
                var inGap: [GapRecord] = []
                var scan = cursor
                while scan < gapsByIndex.count, gapsByIndex[scan].index < next.firstRecord {
                    inGap.append(gapsByIndex[scan]); scan += 1
                }
                guard previous.finished, inGap.count == 1 else { continue }
                let cost = next.context - previous.context - previous.usage.output
                if let loaded = inGap[0].references {
                    if loaded.count == 1, cost > 0 { definitionLoads[loaded[0], default: []].append(cost) }
                    continue
                }
                guard let tool = inGap[0].tool, inGap[0].chars >= 400, cost > 0 else { continue }
                calibration[tool, default: ToolCalibrationSample()] += ToolCalibrationSample(pairs: 1, chars: inGap[0].chars, tokens: cost)
            }
        }

        var effortByLevel: [String: Int] = [:]
        for k in requestOrder { if let e = requests[k]?.effort { effortByLevel[e, default: 0] += 1 } }

        // Not for a branch: its first request carries the whole conversation it branched from, which is not what
        // this session loaded before its first prompt, and it would sit in the startup median as if it were.
        let firstCtx = copiedRecords > 0 ? nil : requestOrder.lazy.compactMap { requests[$0] }.first { $0.context > 0 }?.context
        let lastCtx = requestOrder.reversed().lazy.compactMap { requests[$0] }.first { $0.context > 0 }?.context
        let sortedModels = ModelRanking.ranked(models)
        let maxContext = requests.values.map(\.context).max() ?? 0
        let effectiveSettingsModel = settingsModel ?? ""
        // A natively 1M model runs with that window whatever its name says; the forecast already reads it so
        // (`ClaudeModelBudget.window`), and a session under 200K on one showed as filling a 200K window.
        let window = (sortedModels.first?.contains("[1m]") == true || maxContext > 200_000 || (effectiveSettingsModel.contains("[1m]") && sortedModels.first.map { effectiveSettingsModel.hasPrefix($0) } == true))
            ? 1_000_000 : ClaudeModelBudget.window(model: sortedModels.first, fallback: 200_000)
        // Keep the execution folder, including a spawned worktree. The association rollup handles grouping.
        let project = cwd ?? (child == nil ? decodeProjectDir(url.deletingLastPathComponent().lastPathComponent) : "")
        let managedWorktree = child != nil && (meta.worktreePath.flatMap { wt in cwd.map { $0 == wt || $0.hasPrefix(wt + "/") } } ?? false)
        let childTitle = [meta.agentType, child?.workflowRunId].compactMap { $0 }.joined(separator: " · ")
        var rec = SessionRecord(agent: .claude, sessionId: sessionId, projectPath: project,
                                title: title.isEmpty ? (isSidechainFile ? (childTitle.isEmpty ? "Sub-agent run" : childTitle) : String(firstPrompt.prefix(80))) : title,
                             firstPrompt: firstPrompt, startedAt: started, endedAt: ended, models: sortedModels, usage: usage, costEstimate: priced && !requests.isEmpty ? cost : nil,
                             turns: requests.count, userMessages: userMessages, toolCalls: toolCalls, toolResultChars: toolResultChars, skillsInvoked: skills, agentsSpawned: agents,
                             commandsInvoked: commands, firstTurnContextTokens: firstCtx, lastContextTokens: lastCtx, contextWindow: window, transcriptPath: url.path,
                             transcriptBytes: FS.fileSize(url), cliVersion: version, gitBranch: branch, isSubagent: isSidechainFile, source: d_source(cwd: cwd),
                             resumeCommand: isSidechainFile ? nil : "claude --resume \(Shell.quote(sessionId))", toolErrors: toolErrors, toolTimeouts: toolTimeouts,
                             toolResultImages: toolResultImages, toolResultImageTokens: toolResultImageTokens, imagesWithoutDimensions: imagesWithoutDimensions)
        rec.firstPromptCharacters = firstPromptCharacters
        memoryActivity.apply(to: &rec, full: readComplete)
        rec.branchedFrom = branchedFrom
        rec.resumeDirectorySource = cwd == nil ? .inferred : .recorded
        rec.usageAvailability = UsageAvailability(observed: usageObserved ?? [],
            required: [.input, .output, .cacheRead, .cacheWrite])
        if managedWorktree {
            rec.projectAssociation = ProjectAssociation(location: .unknown, evidence: .unavailable,
                issue: "This run uses a managed worktree; its project comes from the parent conversation.", managedWorkingDirectory: true)
        }
        rec.vendorCostUSD = vendorCost
        tiers.apply(to: &rec)
        rec.vendorUsage = vendorUsage
        rec.toolResultCount = toolResultCount
        rec.toolResultMaxChars = toolResultMaxChars
        rec.toolCalibration = calibration
        rec.toolDefinitionLoads = definitionLoads.isEmpty ? nil : definitionLoads
        rec.fileReads = fileReads
        rec.effortByLevel = effortByLevel
        rec.transcriptFullyParsed = readComplete
        record.apply(to: &rec, agent: .claude)
        if let child {
            // A run spawned by another run names its spawner, so the tree keeps its shape instead of every
            // descendant hanging off the session directory. The sidecar writes the bare agent id while a run's
            // own id comes from its file name, so the prefix has to be put back or the link resolves to
            // nothing and the run — with everything below it — falls out of its session's total.
            rec.parentSessionId = meta.parentAgentId.map { id in
                "\(child.parentSessionId):\(id.hasPrefix("agent-") ? id : "agent-\(id)")"
            } ?? child.parentSessionId
            rec.workflowRunId = child.workflowRunId
            rec.agentType = meta.agentType
            rec.spawnDepth = meta.spawnDepth
            rec.worktreePath = meta.worktreePath
        }
        return (rec, !readComplete)
    }

    private static func d_source(cwd: String?) -> String? { nil }

    static func decodeProjectDir(_ name: String) -> String {
        // Best effort: `-Users-me-Desktop-project` → `/Users/me/Desktop/project` (underscores/dots are lost).
        name.replacingOccurrences(of: "-", with: "/")
    }

    static func timestamp(in line: Data) -> Date? {
        date(JSONL.string(line, topLevelKey: "timestamp"))
    }
}

// MARK: - Codex

enum CodexSessions {
    /// What a `token_count` event says the thread's context is, and whether Codex had just rebuilt it.
    ///
    /// Codex writes a `token_count` immediately after it compacts a thread whose `last_token_usage` is zero in
    /// every component but `total_tokens` — the size of the history it kept. Reading `input_tokens` verbatim
    /// therefore reported "Context 0" for a thread that was live and full, which is what the Live Runtime card
    /// showed on 2026-09-07 for a Codex thread at 63 % of a 258K window.
    ///
    /// Reaching back for the newest non-zero counter instead would be wrong by more, and always in the same
    /// direction: measured over this Mac's rollouts, all 1,529 zeroed counters follow a `compacted` or
    /// `context_compacted` record, and in 1,482 of the 1,526 with a later turn the context that resumes is
    /// *smaller* than `total_tokens`, not larger. The counter before a zero is the pre-compaction size — 250K
    /// against the 20K actually retained in the thread sampled here. So the retained size is the reading, and
    /// the card says the thread has just compacted rather than pretending the number is an ordinary turn's.
    struct ContextReading: Sendable, Equatable {
        var tokens: Int
        /// True when this came from a compaction marker: the history Codex kept, before the next turn adds to it.
        var justCompacted: Bool
    }

    /// `info.last_token_usage` from one `token_count` payload, or nil when it carries no usable number.
    static func contextReading(fromInfo info: [String: Any]) -> ContextReading? {
        guard let last = info["last_token_usage"] as? [String: Any] else { return nil }
        if case let i = TokenUsage.count(last.int("input_tokens")), i > 0 { return ContextReading(tokens: i, justCompacted: false) }
        if case let t = TokenUsage.count(last.int("total_tokens")), t > 0 { return ContextReading(tokens: t, justCompacted: true) }
        return nil
    }

    /// The newest context reading in a rollout's last `bytes`, for the live card.
    ///
    /// Scans backwards over the whole tail rather than stopping at the first `token_count`: a rate-limit
    /// refresh is also a `token_count` and carries `info: null`, and a zeroed counter whose `total_tokens` is
    /// missing carries nothing either. Both are skipped in favour of the newest event that does say something.
    static func liveContext(rollout url: URL, bytes: Int = 256 * 1024) -> ContextReading? {
        guard let tail = JSONL.tail(of: url, bytes: bytes) else { return nil }
        var newest: ContextReading?
        JSONL.forEachLine(in: tail, reversed: true) { line in
            guard JSONL.contains(line, "\"token_count\""),
                  let d = JSONL.object(line), let p = d["payload"] as? [String: Any],
                  p.string("type") == "token_count", let info = p["info"] as? [String: Any] else { return true }
            newest = contextReading(fromInfo: info)
            return newest == nil
        }
        return newest
    }

    /// Every context reading in a rollout's last `bytes`, oldest first, for the live card's shape.
    ///
    /// The sibling of `liveContext(rollout:bytes:)`, which returns only the newest. Same two exclusions, for
    /// the same reasons: a rate-limit refresh is also a `token_count` and carries `info: null` — 16 of the
    /// 56,974 events in the 400 newest rollouts here — and a counter with no usable number in it is skipped
    /// rather than drawn as a turn at zero. A zeroed counter with a `total_tokens` is kept and marked
    /// `justCompacted`, because that number is the history Codex retained, not a zero.
    static func liveContextSeries(rollout url: URL, bytes: Int = 256 * 1024) -> [ContextReading] {
        guard let tail = JSONL.tail(of: url, bytes: bytes) else { return [] }
        return liveContextSeries(in: tail)
    }

    /// Parses an already-read tail so the monitor can cache successful empty reads and retry failed ones.
    static func liveContextSeries(in tail: Data) -> [ContextReading] {
        var out: [ContextReading] = []
        JSONL.forEachLine(in: tail) { line in
            guard JSONL.contains(line, "\"token_count\""),
                  let d = JSONL.object(line), let p = d["payload"] as? [String: Any],
                  p.string("type") == "token_count", let info = p["info"] as? [String: Any],
                  let r = contextReading(fromInfo: info) else { return true }
            out.append(r)
            return true
        }
        return out
    }

    /// The user's own words inside a first message Codex has wrapped, or "" when there are none.
    ///
    /// Two wrappers, both measured over this Mac's rollouts. A thread's first user item is usually an
    /// envelope rather than a request: of 120 threads whose state-database row carries no text at all, 51
    /// open with `<recommended_plugins>…</recommended_plugins><environment_context>…</environment_context>`
    /// and nothing else, and 53 with the same pair around a `# AGENTS.md instructions` heading and its
    /// `<INSTRUCTIONS>` block. Separately, a message carrying attachments arrives as a "# Files pasted by the
    /// user:" manifest whose request follows a "## My request:" heading — 8 of 8 threads here whose stored
    /// title takes that shape. Quoting either verbatim titles a thread with text the user never wrote, which
    /// is how 663 threads came to read "Sub-agent thread" and 10 of the 12 newest "Untitled thread".
    ///
    /// Only unwrapping happens here: what survives is the user's own sentence, quoted, never summarised.
    /// An envelope with nothing after it yields "" — that is a thread whose request is genuinely not in the
    /// rollout (53 of the 120), and the caller tries the next user item and then the generic label.
    static func requestText(_ raw: String) -> String {
        for line in request(raw).split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { return String(t.prefix(300)) }
        }
        return ""
    }

    /// The same words whole, line breaks kept, up to 300 characters: what `SessionRecord.firstPrompt` holds for every
    /// agent, and what the handoff note quotes and marks as cut at that length. `requestText`'s first line is a title.
    /// Stored as the first prompt, "Fix the flaky export test" stood for the paragraph under it with no mark of the
    /// cut, and a one-prompt session quoted that prompt twice, its first line as the first and all of it as the last.
    static func requestBody(_ raw: String) -> String {
        String(request(raw).trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
    }

    /// The person's own words in a Codex user message, which `TranscriptSearch.codexUserWords` reads too.
    ///
    /// The leading blocks Codex injects go first, and the request marker counts only under a client's manifest heading
    /// (`TranscriptSearch.codexManifests`); a manifest with no marker holds nothing typed. The last marker, not the
    /// first: a pasted file can quote it. The IDE extension's heading names Codex; unread, its whole manifest — the
    /// active file and the open tabs — was the thread's first prompt. Looked for anywhere, a bare "My request:" cut a
    /// plain prompt to its second half, and inside an AGENTS.md block cut the block open, so the fragment after it was
    /// the first prompt of every thread in that project.
    static func request(_ raw: String) -> Substring {
        if let goal = userGoal(raw) { return Substring(goal) }
        let s = withoutInjectedBlocks(Substring(raw))
        guard TranscriptSearch.codexManifests.contains(where: { s.hasPrefix($0) }) else { return s }
        guard let marker = s.range(of: "## My request for Codex:", options: .backwards) ?? s.range(of: "## My request:", options: .backwards) else { return "" }
        return withoutInjectedBlocks(s[marker.upperBound...])
    }

    /// The goal a person set with `/goal`, which is their request: nil for any other message, "" when Codex left the
    /// words out ("[objective omitted; exceeds the evidence limit]").
    ///
    /// Codex records it as a `user` item in its own block — `<codex_internal_context source="user_goal">` and the line
    /// `User set the goal: "…"`, the goal's line breaks escaped — and, in 8 of 10 such threads here, as nothing else. As
    /// an injected block it was taken off whole, so a thread run on a goal counted 0 prompts beside 33 turns and got
    /// no work note. A block that only changes the goal's status (`User set goal status: "paused".`) is not a request,
    /// nor are the `source="goal"` turns Codex continues the goal with.
    static func userGoal(_ raw: String) -> String? {
        let s = Substring(raw).drop { $0.isWhitespace }
        guard s.hasPrefix(#"<codex_internal_context source="user_goal">"#), let set = s.range(of: "\nUser set the goal: ") else { return nil }
        let line = s[set.upperBound...].prefix { !$0.isNewline }
        guard line.count >= 2, line.first == "\"", line.last == "\"" else { return "" }
        if let words = try? JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed) as? String { return words }
        return String(line.dropFirst().dropLast())
    }

    /// Consumes the run of `<tag>…</tag>` blocks a first user message opens with.
    ///
    /// A block is only consumed once its closing tag is found, so an unterminated `<` — likelier to be the
    /// user's own text than an envelope — is left where it is. A markdown heading is consumed only when a
    /// block follows it, which is what separates "# AGENTS.md instructions" before `<INSTRUCTIONS>` from a
    /// heading the user typed.
    static func withoutInjectedBlocks(_ input: Substring) -> Substring {
        var s = input.drop { $0.isWhitespace }
        while true {
            var candidate = s
            if candidate.first == "#", let nl = candidate.firstIndex(where: \.isNewline) {
                candidate = candidate[candidate.index(after: nl)...].drop { $0.isWhitespace }
            }
            guard candidate.first == "<" else { return s }
            let name = candidate.dropFirst().prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
            guard !name.isEmpty, let close = candidate.range(of: "</\(name)>") else { return s }
            s = candidate[close.upperBound...].drop { $0.isWhitespace }
        }
    }

    /// What a thread is called, from the first source that carries the user's own words.
    ///
    /// `name` first — it is the short label Codex generates for a thread, and the only candidate written to
    /// be a title. Then the three state-database columns that hold the opening text, then what the rollout
    /// yielded, each unwrapped by `requestText`. The generic label means every one of them was empty.
    static func title(name: String, stored: [String], fromRollout: String, isSubagent: Bool,
                      agentRole: String = "", agentNickname: String = "") -> String {
        if let n = name.nonEmpty { return String(n.prefix(80)) }
        for candidate in stored + [fromRollout] {
            if let t = requestText(candidate).nonEmpty { return String(t.prefix(80)) }
        }
        // A thread Codex spawned is named by Codex, not by the user: its task arrives outside the rollout, so
        // there is no request to quote. `agent_role · agent_nickname` is that name, copied from the state
        // database — 652 of the 667 threads with no request text carry one — rather than 505 rows all
        // reading "Sub-agent thread". Nothing here is composed: both halves are Codex's own strings.
        let spawned = [agentRole.nonEmpty, agentNickname.nonEmpty].compactMap { $0 }
        if !spawned.isEmpty { return String(spawned.joined(separator: " · ").prefix(80)) }
        return isSubagent ? "Sub-agent thread" : "Untitled conversation"
    }

    /// A tool result's own text, whichever shape the rollout uses: older Codex writes `output` as a string,
    /// newer Codex as a list of `{type, text}` parts — 897 of 963 outputs on this Mac are lists.
    static func outputText(_ output: Any?) -> String {
        if let s = output as? String { return s }
        if let parts = output as? [[String: Any]] { return parts.compactMap { $0.string("text") }.joined(separator: "\n") }
        return ""
    }

    /// The images a tool result returned, sized from their own bytes. Codex embeds them as a data URL in an
    /// `input_image` part; 133 of them sit in this Mac's rollouts, and counting them as neither text nor image
    /// would leave a Codex screenshot costing nothing at all.
    static func outputImages(_ output: Any?) -> [(width: Int, height: Int)?] {
        guard let parts = output as? [[String: Any]] else { return [] }
        return parts.filter { $0.string("type") == "input_image" }.map { part in
            guard let url = part.string("image_url"), url.hasPrefix("data:"), let comma = url.firstIndex(of: ",") else { return nil }
            return TokenEstimator.imageDimensions(base64: url[url.index(after: comma)...])
        }
    }

    struct Thread: Sendable {
        var id: String; var rolloutPath: String; var createdAt: Date; var updatedAt: Date; var cwd: String; var title: String; var tokensUsed: Int
        var model: String?; var gitBranch: String?; var cliVersion: String?; var firstUserMessage: String; var archived: Bool; var isSubagent: Bool; var source: String
        /// `threads.thread_source`: "user", "subagent", "guardian_review", "voice" or empty.
        var threadSource: String = ""
        var originator: String? = nil
        /// `threads.reasoning_effort`, the level Codex records per thread in its own state database.
        ///
        /// Populated on 2,230 of this Mac's 2,286 threads, and it agreed with the per-turn `turn_context`
        /// tally on all 32 threads sampled where both existed. It is the only level available for a thread
        /// whose rollout Herdway reads from the tail alone — 1,187 of 1,630 inside a 90-day window — and
        /// reporting those as "Codex recorded no level" described a gap Herdway had made, not one Codex left.
        var reasoningEffort: String? = nil
        /// `threads.preview`, the same opening text as `title` on every row here that has both.
        var preview: String = ""
        /// `threads.name`: the short label Codex generates for a thread, null on 2,129 of this Mac's 2,292.
        var name: String = ""
        /// `threads.agent_role` and `threads.agent_nickname`: what Codex calls a thread it spawned itself.
        /// Present on 574 and 652 of the 667 threads here that carry no request text of any kind, which is
        /// what a spawned thread usually is — its task reaches it outside the rollout.
        var agentRole: String = ""
        var agentNickname: String = ""
        /// Association metadata is resolved separately, so this field does not invalidate a rollout parse.
        var projectId: String? = nil

        /// The state-database fields a record copies, folded into one string for the session cache.
        ///
        /// Codex fills a thread's `title` and later its `name` *after* the thread starts, and the rollout is
        /// finished by then. Fingerprinting the rollout alone therefore froze each record at whatever the
        /// database held the first time Herdway saw it — usually nothing — and no later pass ever looked
        /// again: 935 of the 1,590 Codex rows reading "Untitled thread" on 2026-09-07 had a title in
        /// `state_5.sqlite` at the time, including nine of the ten newest.
        var stateFingerprint: String {
            [title, preview, firstUserMessage, cwd, model ?? "", cliVersion ?? "", threadSource, source, originator ?? "",
             reasoningEffort ?? "", name, agentRole, agentNickname, String(tokensUsed), archived ? "1" : "0",
             gitBranch ?? "", String(createdAt.timeIntervalSince1970), String(updatedAt.timeIntervalSince1970)].joined(separator: "\u{1}")
        }
    }

    /// The `threads` rows updated since `cutoff`, newest first, over whichever of the columns this Codex's
    /// schema has (`SQLite.answer(columns:…)`) — or why there are none. A row without its id, rollout path or
    /// dates is no thread at all, so a schema missing one of those is a failure that names it.
    ///
    /// `read` rather than `query`, because the caller changes *source* on an empty answer rather than merely
    /// reporting less: see `SQLite.ReadFailure`.
    static func threadRows(db: String, cutoff: Date, ids: [String]? = nil, limit: Int? = nil) -> Result<[[String: Any]], SQLite.ReadFailure> {
        let selection = ids.map { "id IN (" + Array(repeating: "?", count: $0.count).joined(separator: ",") + ")" } ?? "updated_at >= ?"
        return SQLite.answer(columns: ["id", "rollout_path", "created_at", "updated_at", "cwd", "title", "tokens_used", "model", "git_branch", "cli_version",
                                "first_user_message", "archived", "thread_source", "source", "name", "reasoning_effort", "preview", "agent_role",
                                "agent_nickname", "project_id", "originator"], required: ["id", "rollout_path", "created_at", "updated_at"], from: "threads", path: db,
                      tail: "WHERE " + selection + " ORDER BY updated_at DESC" + (limit.map { " LIMIT \(max(1, min(64, $0)))" } ?? ""), binds: ids ?? [String(Int(cutoff.timeIntervalSince1970))]).result
    }

    /// What the folder walk below cannot recover, in the order it costs the user most. Named once here so the
    /// phase line, the Sessions header, the Doctor's finding and the diagnostic report say the same thing.
    static let degradedFields = "model (and therefore cost), project, CLI version and thread source"

    /// The sentence a degraded Codex read puts on the coverage, for `failure`.
    static func degradedNote(_ failure: SQLite.ReadFailure, threads: Int) -> String {
        let head = "Codex's session database \(failure.clause), so "
        guard threads > 0 else {
            // The walk found nothing either — an empty `sessions/`, or one macOS would not let Herdway read.
            // "Codex has no sessions" would be Herdway's own failure printed as the agent's.
            return head + "no Codex session could be read at all; the rollout files gave nothing to stand in for it. Quit Codex and rescan."
        }
        return head + "\(threads.formatted()) thread\(threads == 1 ? " was" : "s were") read from the rollout files alone: \(degradedFields) are missing for \(threads == 1 ? "it" : "them"). Quit Codex and rescan."
    }

    /// Where a thread's rollout is now. `rollout_path` keeps the name Codex first wrote, while Codex moves an archived
    /// thread's rollout to `archived_sessions/` and, from 0.163, compresses a rollout it has finished with into
    /// `<name>.zst` beside it and removes the original — 1,666 of the 1,824 threads in this Mac's 90-day window on
    /// 2026-10-18, every one of which was read as a transcript "no longer on disk". The plain file first, the one
    /// Codex writes to; the recorded path when none is there, so a rollout that is gone stays missing.
    static func rolloutFile(_ path: String, home: URL) -> String {
        let archived = home.appending(path: "archived_sessions/\(URL(fileURLWithPath: path).lastPathComponent)").path
        return [path, path + ".zst", archived, archived + ".zst"].first { FS.exists(URL(fileURLWithPath: $0)) } ?? path
    }

    /// How much a rollout holds, for deciding how to read it: for a compressed one, the content size its frame header
    /// gives — the 60 MB that `readsInFull` bounds is what is parsed — not the third of that it takes on disk.
    static func contentBytes(_ url: URL) -> Int64 {
        if Zstd.isCompressed(url), let size = Zstd.contentSize(of: url) { return Int64(clamping: size) }
        return FS.fileSize(url)
    }

    static func threads(cutoff: Date, home: URL = AgentKind.codex.homeDirectory, ids: [String]? = nil, limit: Int? = nil, allowFallback: Bool = true) -> (threads: [Thread], depth: StoreDepth) {
        let db = home.appending(path: "state_5.sqlite")
        var out: [Thread] = []
        var depth = StoreDepth()
        // Nil once the database has answered — with rows or with none. Non-nil means the walk below is
        // standing in for an index Herdway could not read, which is a different claim and is reported as one.
        var failure: SQLite.ReadFailure? = .missing
        if FS.exists(db) {
            // How far the store reaches, asked of the index rather than by reading the rows it excludes.
            // Codex deletes nothing, so on this Mac this is 353 days against a 90-day window.
            for r in (ids == nil && limit == nil ? SQLite.query(path: db.path, sql: "SELECT MIN(created_at) AS oldest, SUM(CASE WHEN updated_at < CAST(? AS INTEGER) THEN 1 ELSE 0 END) AS outside FROM threads",
                                  binds: [String(Int(cutoff.timeIntervalSince1970))]) : []) {
                if let o = r["oldest"] as? Int, o > 0 { depth.note(Date(timeIntervalSince1970: Double(o))) }
                depth.outsideWindow = (r["outside"] as? Int) ?? 0
            }
            let rows: [[String: Any]]
            switch threadRows(db: db.path, cutoff: cutoff, ids: ids, limit: limit) {
            case .success(let r): rows = r; failure = nil
            case .failure(let f): rows = []; failure = f
            }
            for r in rows {
                guard let id = r["id"] as? String, let path = r["rollout_path"] as? String else { continue }
                let resolved = rolloutFile(path, home: home)
                let ts = (r["thread_source"] as? String) ?? ""
                out.append(Thread(id: id, rolloutPath: resolved, createdAt: Date(timeIntervalSince1970: Double((r["created_at"] as? Int) ?? 0)),
                                  updatedAt: Date(timeIntervalSince1970: Double((r["updated_at"] as? Int) ?? 0)), cwd: (r["cwd"] as? String) ?? "",
                                  title: (r["title"] as? String) ?? "", tokensUsed: (r["tokens_used"] as? Int) ?? 0, model: r["model"] as? String,
                                  gitBranch: r["git_branch"] as? String, cliVersion: r["cli_version"] as? String, firstUserMessage: (r["first_user_message"] as? String) ?? "",
                                  archived: ((r["archived"] as? Int) ?? 0) != 0, isSubagent: ts == "subagent" || ((r["source"] as? String) ?? "").contains("subagent"), source: (r["source"] as? String) ?? "",
                                  threadSource: ts, originator: r["originator"] as? String, reasoningEffort: (r["reasoning_effort"] as? String)?.nonEmpty,
                                  preview: (r["preview"] as? String) ?? "", name: (r["name"] as? String) ?? "",
                                  agentRole: (r["agent_role"] as? String) ?? "", agentNickname: (r["agent_nickname"] as? String) ?? "",
                                  projectId: (r["project_id"] as? String)?.nonEmpty))
            }
        }
        if out.isEmpty && allowFallback {
            // Fallback: walk the sessions tree. It recovers the rollout file and its timestamps and nothing
            // else — `degradedFields` — so it is a partial index, and when it stands in for a database that
            // refused rather than for one that is absent or genuinely empty, `depth.degraded` says so. It
            // still runs in that case: a partial index beats none, and the rollout's own `session_meta`
            // restores the project and the model for every thread the full parse reaches.
            let root = home.appending(path: "sessions")
            let outsideFromIndex = depth.outsideWindow, oldestFromIndex = depth.oldest
            depth = StoreDepth()
            if let en = FS.deepEnumerator(of: root, keys: [.contentModificationDateKey]) {
                // A compressed rollout (`rolloutFile`) is a thread like any other; when both forms of one are there, the
                // plain one is the one Codex is writing.
                var files: [String: URL] = [:], order: [String] = []
                let wantedIDs = ids.map(Set.init)
                for case let f as URL in en {
                    let name = f.lastPathComponent
                    let compressed = name.hasSuffix(".jsonl.zst")
                    guard compressed || f.pathExtension == "jsonl" else { continue }
                    let id = String(name.dropLast(compressed ? 10 : 6).suffix(36))
                    if let wantedIDs, !wantedIDs.contains(id) { continue }
                    if let held = files[id] {
                        if compressed || !Zstd.isCompressed(held) { continue }
                    } else {
                        order.append(id)
                    }
                    files[id] = f
                }
                for id in order {
                    guard let f = files[id], let m = FS.modificationDate(f) else { continue }
                    depth.note(m)
                    guard m >= cutoff else { depth.outsideWindow += 1; continue }
                    out.append(Thread(id: id, rolloutPath: f.path, createdAt: m, updatedAt: m, cwd: "", title: "", tokensUsed: 0, model: nil, gitBranch: nil, cliVersion: nil, firstUserMessage: "", archived: false, isSubagent: false, source: "cli", threadSource: ""))
                }
            }
            // A database that answered the depth query keeps that answer: it is the store's own count, and the
            // walk's is bounded by whatever `sessions/` still holds.
            if failure == nil {
                depth.outsideWindow = max(depth.outsideWindow, outsideFromIndex)
                depth.note(oldestFromIndex)
                if !out.isEmpty {
                    depth.windowMismatch = "Codex's session database returned no usable threads in this history window, while \(Format.count(out.count, "rollout file")) had modification dates inside it. Herdway used those files as a fallback; their dates and \(degradedFields) may be inaccurate or missing."
                }
            }
            // `.missing` is not a degraded read. A Mac where Codex has written rollouts but no database is a
            // Codex old enough to have had none, and the walk is the whole of what that store offers.
            if let failure, failure != .missing {
                depth.degraded = degradedNote(failure, threads: out.count)
            }
        }
        return (out, depth)
    }

    /// Cumulative usage a child thread inherited rather than spent.
    ///
    /// A Codex thread running in `legacy` history mode replays its parent's entire history into its own log the
    /// moment it starts, and `total_token_usage` counts every replayed turn. Measured over this Mac's 90-day
    /// window: 271 of 968 child threads do this, and 27.7 % of the raw Codex total is the same tokens counted
    /// twice. The replayed events are written in one burst at thread creation, so the run of `token_count`
    /// events stamped within `replayWindow` of `session_meta.timestamp` is the inherited prefix — a rule that
    /// held for all 271 of them: each baseline matched an event in the parent's own counter exactly.
    ///
    /// The window is not the only boundary. 330 of this Mac's spawned threads (2026-08-19 to 08-21) carry one
    /// timestamp on every line, replay and the child's own turns alike, so every counter falls inside it and
    /// the child's whole run was taken for replay. The child's own conversation begins at its first
    /// `inter_agent_communication_metadata` record, and the prefix ends there too: on the 645 other spawned
    /// threads, whose timestamps do separate the two, the counters before that record are exactly the ones
    /// the window takes (645 of 645), and on the 330 they are exactly the counters that match the parent's
    /// own wherever its rollout holds them (268 of 330).
    static let replayWindow: TimeInterval = 2

    /// The `token_count` lines of a spawned child's or a fork's replayed prefix, so the quota history can leave them out.
    ///
    /// The prefix `replayBaseline` draws for the counters carries the parent's `rate_limits` too, every one stamped with
    /// the child's creation time. One child here wrote 25 five-hour readings within 2 ms, from 12 % (of a period that
    /// had reset 77 minutes earlier) to 82 %, and the chart drew a drop to 19 % and back at one instant; over 90 days,
    /// 381 children and forks replayed 3,242 such readings. The same boundary as the counters: a line stamped after
    /// `replayWindow`, or the child's first `inter_agent_communication_metadata`, ends it.
    ///
    /// Fed every line of a whole rollout from its first. A tail does not start at the head and is not fed to it.
    struct ReplayedPrefix {
        private enum State { case head, inPrefix(until: Date), over }
        private var state = State.head

        init() {}

        mutating func isReplayed(_ line: Data) -> Bool {
            switch state {
            case .over:
                return false
            case .head:
                state = .over
                guard let d = JSONL.object(line), let p = d["payload"] as? [String: Any],
                      p.string("parent_thread_id")?.nonEmpty != nil || p.string("forked_from_id")?.nonEmpty != nil,
                      let m = ClaudeTranscripts.date(p.string("timestamp") ?? "") else { return false }
                state = .inPrefix(until: m.addingTimeInterval(replayWindow))
                return false
            case .inPrefix(let limit):
                if JSONL.contains(line, "\"inter_agent_communication_metadata\""),
                   JSONL.object(line)?.string("type") == "inter_agent_communication_metadata" {
                    state = .over
                    return false
                }
                guard JSONL.contains(line, "\"token_count\""),
                      let d = JSONL.object(line), let ts = ClaudeTranscripts.date(d.string("timestamp") ?? "") else { return false }
                guard ts <= limit else { state = .over; return false }
                return true
            }
        }
    }

    /// `ReplayedPrefix`'s boundary for a reader that holds only a rollout's end — the live quota reading.
    ///
    /// The time after which a `token_count` is the thread's own, read from the rollout's first line; nil for a
    /// thread that is neither a spawned child nor a fork, which replays nothing.
    static func replayLimit(firstLine: Data?) -> Date? {
        guard let firstLine, let d = JSONL.object(firstLine), let p = d["payload"] as? [String: Any],
              p.string("parent_thread_id")?.nonEmpty != nil || p.string("forked_from_id")?.nonEmpty != nil,
              let m = ClaudeTranscripts.date(p.string("timestamp") ?? "") else { return nil }
        return m.addingTimeInterval(replayWindow)
    }

    /// Where the thread's own records begin in `tail`: the start of the first line that ends the replayed prefix
    /// (its first `inter_agent_communication_metadata`, or a `token_count` stamped after `limit`), or the tail's end
    /// when every counter in it is replay. A tail that begins past the prefix ends it at its first counter.
    static func replayedPrefixEnd(in tail: Data, limit: Date) -> Data.Index {
        var end = tail.endIndex
        JSONL.forEachLine(in: tail) { line in
            if JSONL.contains(line, "\"inter_agent_communication_metadata\""),
               JSONL.object(line)?.string("type") == "inter_agent_communication_metadata" {
                end = line.startIndex
                return false
            }
            guard JSONL.contains(line, "\"token_count\""),
                  let d = JSONL.object(line), let ts = ClaudeTranscripts.date(d.string("timestamp") ?? "") else { return true }
            if ts > limit { end = line.startIndex; return false }
            return true
        }
        return end
    }

    struct ReplayBaseline {
        var input = 0; var cached = 0; var output = 0; var reasoning = 0; var events = 0
        /// This second pass can fail even after the main rollout pass reached EOF. Its partial prefix must
        /// not become a reusable cost calculation under the same file fingerprint.
        var readFailed = false
    }

    /// One `total_token_usage`, as the restart walk needs it.
    struct CounterReading: Equatable {
        var input = 0, cached = 0, output = 0, reasoning = 0, total = 0
        init(input: Int = 0, cached: Int = 0, output: Int = 0, reasoning: Int = 0, total: Int = 0) {
            self.input = input; self.cached = cached; self.output = output; self.reasoning = reasoning; self.total = total
        }
        init(_ tot: [String: Any]) {
            input = TokenUsage.count(tot.int("input_tokens"))
            cached = TokenUsage.count(tot.int("cached_input_tokens"))
            output = TokenUsage.count(tot.int("output_tokens"))
            reasoning = TokenUsage.count(tot.int("reasoning_output_tokens"))
            total = tot.int("total_tokens").map { TokenUsage.count($0) } ?? (input + output)
        }
    }

    /// One request's own usage (`last_token_usage`), and whether it ran in the Fast tier.
    struct OwnRequest: Equatable, Sendable {
        var uncached = 0, cached = 0, output = 0
        var fast = false
        init(uncached: Int = 0, cached: Int = 0, output: Int = 0, fast: Bool = false) {
            self.uncached = uncached; self.cached = cached; self.output = output; self.fast = fast
        }
        init(_ last: [String: Any]?, fast: Bool) {
            let input = TokenUsage.count(last?.int("input_tokens"))
            cached = min(input, TokenUsage.count(last?.int("cached_input_tokens")))
            uncached = input - cached
            output = TokenUsage.count(last?.int("output_tokens"))
            self.fast = fast
        }
    }

    /// Whether a `service_tier` is the Fast tier. Codex writes `"priority"` (OpenAI renamed priority processing "Fast
    /// mode" on 2026-07-30); `"fast"` is accepted for a build that writes the new name.
    nonisolated static func isFastTier(_ tier: String) -> Bool { ["priority", "fast"].contains(tier.lowercased()) }

    /// The part of `usage` that ran in the Fast tier: each counter of the thread's usage split in the proportion its
    /// own requests' `last_token_usage` ran in each tier. Nil when no request did.
    ///
    /// A proportion, not a sum: `usage` comes from the cumulative counter with restarts and replays already settled,
    /// and the per-request figures are only what divides it between the tiers.
    nonisolated static func fastTierShare(_ requests: [OwnRequest], of usage: TokenUsage) -> (usage: TokenUsage, requests: Int)? {
        let fast = requests.filter(\.fast)
        guard !fast.isEmpty else { return nil }
        func share(_ part: Int, of whole: Int, _ value: Int) -> Int {
            guard whole > 0 else { return 0 }
            return Int((Double(value) * Double(part) / Double(whole)).rounded())
        }
        let all = (uncached: requests.reduce(0) { $0 + $1.uncached }, cached: requests.reduce(0) { $0 + $1.cached },
                   output: requests.reduce(0) { $0 + $1.output })
        let part = (uncached: fast.reduce(0) { $0 + $1.uncached }, cached: fast.reduce(0) { $0 + $1.cached },
                    output: fast.reduce(0) { $0 + $1.output })
        var out = TokenUsage()
        out.input = share(part.uncached, of: all.uncached, usage.input)
        out.cacheRead = share(part.cached, of: all.cached, usage.cacheRead)
        out.output = share(part.output, of: all.output, usage.output)
        return (out, fast.count)
    }

    /// What the segments before the counter's last restart spent, added up.
    ///
    /// `total_token_usage` is cumulative, and Herdway charged a thread its last one. Codex starts that counter
    /// again when a thread is picked up by a new process — after an interrupted turn, a fresh `task_started`
    /// writes a counter equal to its own `last_token_usage` — so the last counter is the last segment's spend,
    /// and everything before it was dropped: 20 of this Mac's threads, one of them charged 117,083,964 tokens
    /// of the 150,888,897 its counters add up to. Codex's own `tokens_used` keeps the last segment too (it equals
    /// the final counter on all 20), which is why it cannot stand in here.
    ///
    /// A fall in `total_tokens` between two consecutive counters marks a restart. Counters inside a spawned
    /// thread's replayed prefix are the parent's and take no part; the last of them is where the thread's own
    /// counting starts, so a restart immediately after the replay is still one. Kept to rollouts read end to
    /// end: a tail cannot see the segments before it, and a record read from its tail says so already
    /// (`transcriptFullyParsed`).
    ///
    /// So does a fall in either component. When a request overflows the context window Codex rewrites the counter
    /// as zeroes with `total_tokens` set to the window (`TokenUsageInfo::fill_to_context_window`), and counts on
    /// from zero after it. Below the window that raises the total rather than lowering it, so the total alone
    /// missed the restart and the segment before it was dropped.
    static func restarts(_ counters: [CounterReading], afterReplayedPrefix prefix: Int) -> CounterReading {
        var out = CounterReading()
        let start = min(max(prefix, 0), counters.count)
        var previous: CounterReading? = start > 0 ? counters[start - 1] : nil
        for c in counters[start...] {
            if let p = previous, c.total < p.total || c.input < p.input || c.output < p.output {
                out.input += p.input; out.cached += p.cached; out.output += p.output; out.reasoning += p.reasoning; out.total += p.total
            }
            previous = c
        }
        return out
    }

    /// Split the same cumulative counters used by `usage` at the model that was in force for each request.
    /// Replayed history is subtracted before attribution, and a restarted counter begins a new segment.
    /// Last-request figures divide Fast spend within each model, as they do for a single-model thread.
    struct ModelSpend {
        var usage = TokenUsage()
        var requests: [OwnRequest] = []
    }

    static func modelSpend(_ counters: [CounterReading], models: [String], requests: [OwnRequest],
                           baseline: ReplayBaseline) -> [String: ModelSpend] {
        guard counters.count == models.count, counters.count == requests.count else { return [:] }
        let start = min(max(baseline.events, 0), counters.count)
        var previous = start > 0 ? counters[start - 1]
            : CounterReading(input: baseline.input, cached: baseline.cached, output: baseline.output,
                             reasoning: baseline.reasoning, total: baseline.input + baseline.output)
        var out: [String: ModelSpend] = [:]
        for i in start..<counters.count {
            let current = counters[i]
            let restarted = current.total < previous.total || current.input < previous.input || current.output < previous.output
            let base = restarted ? CounterReading() : previous
            let input = max(0, current.input - base.input)
            let cached = max(0, current.cached - base.cached)
            let usage = TokenUsage(input: max(0, input - cached), output: max(0, current.output - base.output),
                                   cacheRead: cached, reasoning: max(0, current.reasoning - base.reasoning))
            if usage.total > 0 {
                out[models[i], default: ModelSpend()].usage += usage
            }
            if i == start || current != previous {
                out[models[i], default: ModelSpend()].requests.append(requests[i])
            }
            previous = current
        }
        return out
    }

    /// `seededFork` is for a user fork. One that references its source's history instead of copying it
    /// (`ForkPersistence::Referenced`) writes no inherited counters at all, but Codex seeds its counter from the
    /// source's last one either way (`session/mod.rs`, "Seed usage info from the recorded rollout") and adds
    /// each turn to it, so its first counter is the source's total plus its own first turn: total minus last is
    /// what it inherited.
    ///
    /// A spawned child is seeded the same way when it replays nothing. Its rollout opens straight on its own turn,
    /// and the first counter it writes is already another thread's cumulative total plus one request: 19,099,776
    /// input tokens against a `last_token_usage` of 21,142 in one rollout here, whose parent's own rollout holds a
    /// counter of exactly 19,078,634. With no counter ahead of the child's first turn the baseline stayed at zero and
    /// the child was charged that whole total — 92 of this Mac's 998 spawned threads, 2.76 billion input tokens that
    /// the threads they came from are charged as well, and that the roll-up then added to the parent a second time.
    /// The first counter of a child that inherited nothing equals its own `last_token_usage` (583 of the 675 that
    /// replay nothing), so the same subtraction leaves those at zero.
    static func replayBaseline(rollout url: URL, metaTimestamp: Date, seededFork: Bool = false,
                               detailControl: JSONL.ReadControl? = nil) -> ReplayBaseline {
        var out = ReplayBaseline()
        let limit = metaTimestamp.addingTimeInterval(replayWindow)
        var reachedPrefixEnd = false
        // Past the start of a child's own turn with no replayed counter seen: its first own counter says what its
        // counter started from.
        var awaitingOwnCounter = false
        /// What a counter held before the request it reports: the cumulative total less that request.
        func seed(_ info: [String: Any]) -> ReplayBaseline? {
            guard let tot = info["total_token_usage"] as? [String: Any], let last = info["last_token_usage"] as? [String: Any] else { return nil }
            func inherited(_ key: String) -> Int { max(0, TokenUsage.count(tot.int(key)) - TokenUsage.count(last.int(key))) }
            return ReplayBaseline(input: inherited("input_tokens"), cached: inherited("cached_input_tokens"),
                                  output: inherited("output_tokens"), reasoning: inherited("reasoning_output_tokens"), events: 0)
        }
        let handler: (Data) -> Bool = { line in
            if !awaitingOwnCounter, JSONL.contains(line, "\"inter_agent_communication_metadata\""),
               JSONL.object(line)?.string("type") == "inter_agent_communication_metadata" {
                guard out.events == 0 else {
                    reachedPrefixEnd = true
                    return false
                }
                awaitingOwnCounter = true
                return true
            }
            guard JSONL.contains(line, "\"token_count\"") else { return true }
            if awaitingOwnCounter {
                // The first counter that reports a request. A rate-limit-only event has no `info`, and a marker Codex
                // writes with a zeroed `last_token_usage` (after a compaction) reports none.
                guard let d = JSONL.object(line), let p = d["payload"] as? [String: Any], let info = p["info"] as? [String: Any],
                      TokenUsage.count((info["last_token_usage"] as? [String: Any])?.int("input_tokens")) > 0,
                      let seeded = seed(info) else { return true }
                out = seeded
                reachedPrefixEnd = true
                return false
            }
            guard let d = JSONL.object(line), let ts = ClaudeTranscripts.date(d.string("timestamp") ?? "") else { return true }
            // Only a counter stamped after the window ends the prefix. Codex also writes rate-limit-only
            // `token_count` events with `info: null`; stopping on one of those at the head of a legacy-mode
            // child left the baseline at zero and charged the whole replayed parent history to the child
            // (11 threads and ≈285M input tokens on this Mac).
            guard ts <= limit else {
                guard seededFork, out.events == 0 else {
                    reachedPrefixEnd = true
                    return false
                }
                guard let p = d["payload"] as? [String: Any], let info = p["info"] as? [String: Any], let seeded = seed(info) else { return true }
                out = seeded
                reachedPrefixEnd = true
                return false
            }
            guard let p = d["payload"] as? [String: Any], let info = p["info"] as? [String: Any],
                  let tot = info["total_token_usage"] as? [String: Any] else { return true }
            out = ReplayBaseline(input: TokenUsage.count(tot.int("input_tokens")), cached: TokenUsage.count(tot.int("cached_input_tokens")),
                                 output: TokenUsage.count(tot.int("output_tokens")), reasoning: TokenUsage.count(tot.int("reasoning_output_tokens")),
                                 events: out.events + 1)
            return true
        }
        let complete: Bool
        if var control = detailControl {
            control.progress = { _ in }
            complete = JSONL.boundedLines(at: url, control: control, handler) == .complete
        } else { complete = JSONL.forEachLine(at: url, handler) }
        out.readFailed = !complete && !reachedPrefixEnd
        return out
    }

    /// How many of a rollout's leading counters are history it replayed rather than turns of its own: the ones
    /// `replayBaseline` counts for a spawned child or a fork, and none for any other thread.
    static func replayedCounterCount(rollout url: URL) -> Int {
        guard let head = JSONL.firstLine(of: url), let d = JSONL.object(head), let p = d["payload"] as? [String: Any],
              let m = ClaudeTranscripts.date(p.string("timestamp") ?? "") else { return 0 }
        let parent = p.string("parent_thread_id")?.nonEmpty, fork = p.string("forked_from_id")?.nonEmpty
        guard parent != nil || fork != nil else { return 0 }
        return replayBaseline(rollout: url, metaTimestamp: m, seededFork: fork != nil && parent == nil).events
    }

    static func record(for t: Thread) -> SessionRecord? { indexed(t).record }

    /// What a rollout Herdway does not read in full is read from: its last 256 KB.
    static let tailBytes = 256 * 1024

    /// Whether the index reads a rollout end to end: under 60 MB and updated within the last 14 days,
    /// or a compressed `.jsonl.zst` archive under 60 MB uncompressed (whose tail read must decompress
    /// the entire archive anyway). Anything else is read from its tail (`tailBytes`), deliberately,
    /// and says so in `transcriptFullyParsed`.
    static func readsInFull(size: Int64, updatedAt: Date, now: Date = Date()) -> Bool {
        size < 60_000_000 && updatedAt > now.addingTimeInterval(-14 * 86400)
    }

    /// The record, and every rate-limit sample the same walk went past.
    ///
    /// Codex attaches a `rate_limits` block to every `token_count` event — 19,637 of them in this Mac's 137
    /// September rollouts alone — and this walk has visited each of those lines since it was written, parsed
    /// them and thrown the block away. Collecting them here costs no extra read; see `QuotaHistory`.
    ///
    /// `readInFull` overrides `readsInFull` for the cache audit, which reads a rollout the way its cached
    /// record was read: a thread read in full while it was recent is still compared with a full read after its
    /// 14 days are up.
    static func indexed(_ t: Thread, readInFull: Bool? = nil,
                        detailControl: JSONL.ReadControl? = nil) -> (record: SessionRecord?, samples: [QuotaSample], readFailed: Bool, detailFailure: SessionDetailRead.Failure?) {
        var quota = QuotaHistory.SampleCollector()
        let url = URL(fileURLWithPath: t.rolloutPath)
        var usage = TokenUsage()
        var lastContext: Int? = nil
        var window: Int? = nil
        var model = t.model
        var spendByModel: [String: ModelSpend]?
        var compactionsByModel: [String: TokenUsage] = [:]
        var cwd = t.cwd
        var toolCalls: [String: Int] = [:]
        var toolResultChars: [String: Int] = [:]
        var toolResultCount: [String: Int] = [:]
        var toolResultMaxChars: [String: Int] = [:]
        var toolResultImages: [String: Int] = [:], toolResultImageTokens: [String: Int] = [:]
        var imagesWithoutDimensions = 0
        var toolErrors: [String: Int] = [:], toolTimeouts: [String: Int] = [:]
        var agents: [String: Int] = [:]
        /// The first few user items in the rollout, in order, each still wrapped. A spawned thread has no
        /// `user_message` events at all — 0 of 260 sampled — and its request arrives as a `response_item`
        /// user message behind an injected envelope, so the first item is often not the one that holds it.
        var rolloutUserTexts: [String] = []
        var firstPromptCharacters: Int?
        func countOpening(_ raw: String) {
            let text = Self.request(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if firstPromptCharacters == nil && !text.isEmpty { firstPromptCharacters = text.count }
        }
        let userTextLimit = 4
        var started = t.createdAt, ended = t.updatedAt
        /// When the thread itself last did something, from a rollout read in full: prompts, replies, tools,
        /// turn boundaries and counters of its own. `updated_at` also moves when Codex only reopens a thread and writes `thread_settings_applied`; as the
        /// end, it made a note 37 hours old read as just finished (codex 01a2537c, 2026-12-11) and rewrote one 41 days old.
        var ownActivity: Date? = nil
        func acted(_ at: Date?) { if let at { ownActivity = max(ownActivity ?? at, at) } }
        var turns = 0, userMessages = 0
        var firstContext: Int? = nil
        var parentThreadId: String? = nil
        /// The thread a user fork (`/fork`, `codex fork`, app-server `thread/fork`) was copied from. Codex writes
        /// it instead of `parent_thread_id`: a fork is a thread of its own, not a run its source spawned.
        var forkedFromId: String? = nil
        var threadKind: String? = t.threadSource.nonEmpty
        var metaTimestamp: Date? = nil
        var replayed = 0
        /// Whether a cumulative counter was read at all. A counter that nets to zero once the replay is taken
        /// off is a zero, not a missing reading.
        var counterRead = false
        /// The part of `usage` the thread's own requests ran in Codex's Fast tier, when the whole rollout was read.
        var fast: (usage: TokenUsage, requests: Int)? = nil
        // The level each turn ran at, and the thread-wide setting for the builds that write only that.
        var effortByLevel: [String: Int] = [:]
        /// The turns already given a vote. Codex writes `turn_context` again, same `turn_id`, after each compaction
        /// inside a turn: counted per record, 42 of 233 December threads here held 551 votes for 491 turns.
        var effortTurns: Set<String> = []
        var threadSettingsEffort: String? = nil
        /// False when the rollout was read from the tail alone, or is not on disk at all. See
        /// `SessionRecord.transcriptFullyParsed`: a file Herdway did not read is not a file Codex left empty.
        var memoryActivity = MemoryActivityReader()
        var fullyParsed = false
        /// Different from a deliberate tail read: this source refused while the record was being built.
        var readFailed = false
        var detailFailure: SessionDetailRead.Failure?
        /// Endings, commands and compactions (RECORD_PLAN T89–T95), from a rollout read in full only.
        var record = RecordedOutcomes()
        let exists = FS.exists(url)
        if exists {
            let size = contentBytes(url)
            let fullParse = readInFull ?? readsInFull(size: size, updatedAt: t.updatedAt)
            // The parent link lives in `session_meta`, the rollout's first record. The full parse below skips
            // large or older threads, so read the head unconditionally — one line, not one file.
            // The bounded full walk reads its own complete metadata record below. Avoid an uncancellable
            // second 32 MiB head read before that walk has even reported progress.
            let head = detailControl == nil ? JSONL.firstLine(of: url) : nil
            if !fullParse && size > 0 && head == nil { readFailed = true }
            if let head, let d = JSONL.object(head), let p = d["payload"] as? [String: Any] {
                if let pid = p.string("parent_thread_id"), pid != t.id { parentThreadId = pid }
                if let fid = p.string("forked_from_id"), fid != t.id { forkedFromId = fid }
                memoryActivity.hostRaw = p.string("originator")
                threadKind = p.string("thread_source")?.nonEmpty ?? threadKind
                metaTimestamp = ClaudeTranscripts.date(p.string("timestamp") ?? "")
            }
            var callNames: [String: String] = [:]
            var mcpCompletions: [String: (tool: String, failed: Bool?)] = [:]
            // A text-only failure hint, keyed by call ID. The value says whether it mentions a timeout.
            var mcpOutputFailures: [String: Bool] = [:]
            var lastTokenCount: [String: Any]? = nil
            /// Every cumulative counter in file order, kept only when the whole rollout is read. See `restarts`.
            var counters: [CounterReading] = []
            /// Each of those counters' own request context (`last_token_usage.input_tokens`), in the same order,
            /// so the first one past a replayed prefix can be found once the prefix is known.
            var counterInputs: [Int] = []
            /// Each of those counters' own request (`last_token_usage`), in the same order, and whether it ran in
            /// Codex's Fast tier — the `service_tier` the thread's settings last applied. See `fastTierShare`.
            var counterOwn: [OwnRequest] = []
            var counterModels: [String] = []
            /// `thread_settings_applied.thread_settings.service_tier` is the only place Codex writes the tier: 1,882
            /// such events across this Mac's 2026 rollouts, 650 of them `"priority"` and the rest `"default"`.
            var fastTier = false
            /// Only the first `session_meta` is this rollout's. Codex's own reader says so — "Later SessionMeta
            /// lines can be copied from fork history" (`rollout/src/recorder.rs`) — and a spawned child's replayed
            /// prefix carries its parent's. Taking the last one dated a child to its parent's start and put it in
            /// the parent's folder, so its spend was drawn on the wrong day and could fall outside the window.
            var sawSessionMeta = false
            /// True while the walk is inside the history a user fork copied in when it was made: the same boundary
            /// `replayBaseline` draws for the counters, so the source's tool calls, turns and user messages are
            /// not counted as the fork's either. It ends at the first record stamped after `replayWindow`.
            ///
            /// Forks only. A spawned child writes its own request in that same first second — a `response_item`
            /// user message, since it has no `user_message` events at all — so the window would take the one
            /// thing that names it along with whatever it replayed.
            var inCopiedPrefix = forkedFromId != nil && parentThreadId == nil && metaTimestamp != nil
            var copiedLimit = metaTimestamp?.addingTimeInterval(replayWindow)
            func leavesCopiedPrefix(_ d: [String: Any]) {
                guard inCopiedPrefix, let limit = copiedLimit, let ts = ClaudeTranscripts.date(d.string("timestamp") ?? ""), ts > limit else { return }
                inCopiedPrefix = false
            }
            var replay = fullParse ? ReplayedPrefix() : nil
            /// For a rollout read from its tail, which `ReplayedPrefix` cannot be fed: whether the line in hand lies
            /// before `replayedPrefixEnd`, the boundary the backfill and the live reading draw from the first line.
            var tailReplayed = false
            /// True while the walk is inside the history a spawned child replayed from its parent — the boundary
            /// `ReplayedPrefix` draws for the counters, applied to the records the record plan reads, so a parent's
            /// ended turn, command or compaction is not counted again in each thread it spawned.
            var inChildReplay = parentThreadId != nil && metaTimestamp != nil
            /// Whether the child's own conversation has begun at its first `inter_agent_communication_metadata`.
            var childConversationBegan = false
            /// Reasoning levels of the turns a child's replay holds, by turn id, until the turn completes in this rollout.
            /// The replay carries the parent's `turn_context`s whole, turn id and all, and those never complete here; the
            /// child's own first turn can be written before the boundary too, and does.
            var replayedEfforts: [String: String] = [:]
            /// The folder the turn under way runs in (`turn_context.cwd`), which a relative path in a patch is relative to.
            var turnCwd: String? = nil
            var lineIndex = 0
            var completedItemIDs = Set<String>()
            var retainedIdentifierBytes = 0
            let handler: (Data) -> Bool = { line in
                lineIndex += 1
                let inspected: [String: Any]?
                if let control = detailControl {
                    if control.isCancelled() { return false }
                    guard JSONL.hasBoundedStructure(line) else { detailFailure = .complexRecord; return false }
                    guard let object = JSONL.object(line) else { detailFailure = .malformedRecord(lineIndex); return false }
                    if let failure = SessionDetailRead.validate(object, line: lineIndex) { detailFailure = failure; return false }
                    // Existing counters/call maps are per-record state. Bound the selected read's aggregate
                    // bookkeeping too; a bounded line alone does not bound millions of distinct item IDs.
                    guard lineIndex <= 250_000 else { detailFailure = .recordLimit; return false }
                    if let payload = object.dict("payload") {
                        retainedIdentifierBytes += [payload.string("call_id"), payload.string("name"), payload.string("namespace"), payload.string("model"),
                            payload.string("effort"), payload.string("reason"), payload.dict("thread_settings")?.string("reasoning_effort"), payload.dict("item")?.string("id")]
                            .compactMap { $0 }.reduce(0) { $0 + $1.utf8.count }
                        if let errorCode = payload.dict("error")?["codex_error_info"] {
                            retainedIdentifierBytes += (errorCode as? String)?.utf8.count
                                ?? (errorCode as? [String: Any] ?? [:]).keys.reduce(0) { $0 + $1.utf8.count }
                        }
                        if ["spawn_agent", "spawn_agents_on_csv"].contains(payload.string("name") ?? ""), let arguments = payload.string("arguments") {
                            // The parser can retain agent_type/agent/task_name as a dictionary key. Charging
                            // the whole bounded arguments value is conservative and requires no second tree.
                            retainedIdentifierBytes += arguments.utf8.count
                        }
                        if let paths = payload.dict("item")?.dict("changes")?.keys {
                            retainedIdentifierBytes += paths.reduce(0) { $0 + $1.utf8.count }
                        }
                        guard retainedIdentifierBytes <= 16 << 20 else { detailFailure = .recordLimit; return false }
                    }
                    if lineIndex == 1, object.string("type") != "session_meta" || object.dict("payload")?.string("id") != t.id {
                        detailFailure = .unsupportedRecord(lineIndex); return false
                    }
                    if lineIndex > 1, object.string("type") == "session_meta", object.dict("payload")?.string("id") != t.id,
                       !inCopiedPrefix, !inChildReplay {
                        detailFailure = .unsupportedRecord(lineIndex); return false
                    }
                    if lineIndex == 1, let meta = object.dict("payload") {
                        parentThreadId = meta.string("parent_thread_id").flatMap { $0 != t.id ? $0 : nil }
                        forkedFromId = meta.string("forked_from_id").flatMap { $0 != t.id ? $0 : nil }
                        memoryActivity.hostRaw = meta.string("originator")
                        threadKind = meta.string("thread_source")?.nonEmpty ?? threadKind
                        metaTimestamp = ClaudeTranscripts.date(meta.string("timestamp") ?? "")
                        inCopiedPrefix = forkedFromId != nil && parentThreadId == nil && metaTimestamp != nil
                        inChildReplay = parentThreadId != nil && metaTimestamp != nil
                        copiedLimit = metaTimestamp?.addingTimeInterval(replayWindow)
                    }
                    inspected = object
                } else { inspected = nil }
                let selectedTimestamp = inspected?.string("timestamp").flatMap { ClaudeTranscripts.date($0) }
                if inChildReplay, lineIndex > 1 {
                    if JSONL.contains(line, "\"inter_agent_communication_metadata\""),
                       JSONL.object(line)?.string("type") == "inter_agent_communication_metadata" { inChildReplay = false }
                    else if let limit = copiedLimit, let ts = selectedTimestamp ?? ClaudeTranscripts.timestamp(in: line), ts > limit { inChildReplay = false }
                }
                let replayed = replay?.isReplayed(line) ?? tailReplayed
                // A matching word is only a prefilter: filenames, command arguments and tool output can
                // contain event names too. Only the envelope decides which record this is.
                if JSONL.contains(line, "\"token_count\""), let d = inspected ?? JSONL.object(line),
                   d.string("type") == "event_msg", let p = d.dict("payload"), p.string("type") == "token_count" {
                    // The window history, from the line this walk already has in hand. The rate-limit-only
                    // events below are exactly the ones this is for: they carry no usage at all, which is
                    // why the counter ignores them, and they carry the account's limits. A replayed one is the
                    // parent's old reading under the child's new time.
                    if !replayed, detailControl == nil { quota.add(line: line) }
                    // A rate-limit refresh is also a `token_count`, with `info: null`; it carries no usage and
                    // must not displace the last counter that does.
                    if let info = p.dict("info") {
                        // A context reading and a cumulative total need not both be present. Keep the last
                        // useful value of each, just as liveContext and the request timeline do.
                        if let reading = contextReading(fromInfo: info) { lastContext = reading.tokens }
                        if let size = info.int("model_context_window"), size > 0 { window = size }
                        let total = info.dict("total_token_usage")
                        if total != nil { lastTokenCount = d }
                        leavesCopiedPrefix(d)
                        if fullParse, !inCopiedPrefix, firstContext == nil, let last = info.dict("last_token_usage"), case let i = TokenUsage.count(last.int("input_tokens")), i > 0 { firstContext = i }
                        if fullParse { record.noteCodexCounter(last: info["last_token_usage"] as? [String: Any]) }
                        if fullParse, let tot = total {
                            counters.append(CounterReading(tot))
                            let last = info["last_token_usage"] as? [String: Any]
                            counterInputs.append(TokenUsage.count(last?.int("input_tokens")))
                            counterOwn.append(OwnRequest(last, fast: fastTier))
                            counterModels.append(model ?? "")
                        }
                    }
                    return true
                }
                guard fullParse else { return true }
                // Where a spawned child's own conversation demonstrably begins — its first
                // `inter_agent_communication_metadata` — every user item before it was its parent's, replayed. On this
                // Mac 39 of 42 children replayed their parent's own request there, and it stood as the child's first
                // prompt and, for the children Codex left untitled, as its title. A child of a build that writes no
                // such record keeps its items, since its own request is among them.
                if parentThreadId != nil, !childConversationBegan, JSONL.contains(line, "\"inter_agent_communication_metadata\""),
                   (inspected ?? JSONL.object(line))?.string("type") == "inter_agent_communication_metadata" {
                    childConversationBegan = true
                    rolloutUserTexts.removeAll()
                    firstPromptCharacters = nil
                    return true
                }
                if !inCopiedPrefix && !inChildReplay { memoryActivity.consume(line, agent: .codex) }
                // The envelope's type is a small value even when the payload holds a large tool result.
                // Field order and whitespace must not make the background scan miss a recorded outcome.
                let envelopeType = inspected?.string("type") ?? JSONL.string(line, topLevelKey: "type")
                if envelopeType == "event_msg", JSONL.contains(line, "\"task_started\""),
                   let d = inspected ?? JSONL.object(line), d.dict("payload")?.string("type") == "task_started" {
                    leavesCopiedPrefix(d)
                    guard !inCopiedPrefix, !inChildReplay else { return true }
                    record.lastTurnStartedAt = selectedTimestamp ?? ClaudeTranscripts.date(d.string("timestamp"))
                    acted(record.lastTurnStartedAt)
                }
                if envelopeType == "event_msg", JSONL.contains(line, "\"task_complete\"") || JSONL.contains(line, "\"turn_aborted\""),
                   let d = inspected ?? JSONL.object(line), d.string("type") == "event_msg", let p = d.dict("payload"),
                   p.string("type") == "task_complete" || p.string("type") == "turn_aborted" {
                    leavesCopiedPrefix(d)
                    guard !inCopiedPrefix, !inChildReplay else { return true }
                    if let turn = p.string("turn_id")?.nonEmpty, let e = replayedEfforts.removeValue(forKey: turn),
                       effortTurns.insert(turn).inserted { effortByLevel[e, default: 0] += 1 }
                    let at = ClaudeTranscripts.date(d.string("timestamp") ?? "")
                    acted(at)
                    if var ending = TurnEnding.codexComplete(p, at: at, line: lineIndex) ?? TurnEnding.codexAborted(p, at: at, line: lineIndex) {
                        ending.turnStartedAt = record.lastTurnStartedAt ?? record.lastPromptAt
                        if ending.kind == .finished { record.finishedEnding = ending } else { record.endings.append(ending) }
                    }
                    return true
                }
                if envelopeType == "compacted",
                   let d = inspected ?? JSONL.object(line), d.string("type") == "compacted", let p = d.dict("payload") {
                    leavesCopiedPrefix(d)
                    guard !inCopiedPrefix, !inChildReplay else { return true }
                    let before = record.compactionUsage
                    record.noteCodexCompaction(p, at: ClaudeTranscripts.date(d.string("timestamp") ?? ""), line: lineIndex)
                    let after = record.compactionUsage
                    compactionsByModel[model ?? "", default: TokenUsage()] += TokenUsage(
                        input: after.input - before.input, output: after.output - before.output,
                        cacheRead: after.cacheRead - before.cacheRead, reasoning: after.reasoning - before.reasoning)
                    return true
                }
                // Only completion events carry an outcome; started items may also name changes or commands.
                let completedItem = inspected?.string("type") == "event_msg" && inspected?.dict("payload")?.string("type") == "item_completed"
                    ? inspected?.dict("payload")?.dict("item") : nil
                let itemData = inspected == nil && envelopeType == "event_msg" ? CodexEvents.completedItem(in: line) : nil
                let itemType = completedItem?.string("type") ?? itemData.flatMap { JSONL.string($0, topLevelKey: "type") }
                // Reconnects can persist the same completion twice. Apply the same identity rule to a
                // normal scan and a selected detail read; otherwise reindexing doubles recovered counts.
                let itemID = completedItem?.string("id") ?? itemData.flatMap { JSONL.string($0, topLevelKey: "id") }
                if let itemID, !itemID.isEmpty, !completedItemIDs.insert(itemID).inserted { return true }
                if itemType == "McpToolCall", let id = itemID?.nonEmpty {
                    let at = selectedTimestamp ?? ClaudeTranscripts.timestamp(in: line)
                    if inCopiedPrefix, let limit = copiedLimit, let at, at > limit { inCopiedPrefix = false }
                    guard !inCopiedPrefix, !inChildReplay else { return true }
                    acted(at)
                    func field(_ key: String) -> String? {
                        completedItem?.string(key) ?? itemData.flatMap { JSONL.string($0, topLevelKey: key) }
                    }
                    guard let server = field("server")?.nonEmpty, let tool = field("tool")?.nonEmpty else { return true }
                    if detailControl != nil {
                        retainedIdentifierBytes += server.utf8.count + tool.utf8.count
                        guard retainedIdentifierBytes <= 16 << 20 else { detailFailure = .recordLimit; return false }
                    }
                    let status = field("status")
                    let isError = completedItem?.dict("result")?.bool("isError")
                        ?? itemData.flatMap { JSONL.rawValue($0, topLevelKey: "result") }
                            .flatMap { JSONL.rawValue($0, topLevelKey: "isError") }
                            .flatMap { Bool(String(decoding: $0, as: UTF8.self)) }
                    let failed: Bool? = status == "failed" || isError == true ? true : (status == "completed" ? false : isError)
                    mcpCompletions[id] = ("mcp__\(server)__\(tool)", failed)
                    return true
                }
                // A patch Codex applied, declined or failed (T98): a `FileChange` item, file by file.
                if itemType == "FileChange" {
                    let at = selectedTimestamp ?? ClaudeTranscripts.timestamp(in: line)
                    if inCopiedPrefix, let limit = copiedLimit, let at, at > limit { inCopiedPrefix = false }
                    // Not a source thread's patch copied into a fork, nor a parent's replayed into the child it spawned.
                    guard !inCopiedPrefix, !inChildReplay else { return true }
                    let changes = completedItem.flatMap { CodexEdits.changes($0, cwd: turnCwd ?? cwd) }
                        ?? itemData.flatMap(JSONL.object).flatMap { CodexEdits.changes($0, cwd: turnCwd ?? cwd) }
                    if detailControl != nil, changes?.count != inspected?.dict("payload")?.dict("item")?.dict("changes")?.count {
                        detailFailure = .unsupportedRecord(lineIndex); return false
                    }
                    if detailControl != nil, changes?.contains(where: { $0.path.utf8.count > FileEditLog.longestPath || $0.path.utf8.contains(0) }) == true {
                        detailFailure = .unsupportedRecord(lineIndex); return false
                    }
                    if let changes {
                        acted(at)
                        record.noteCodexChanges(changes, project: cwd, at: at, line: lineIndex)
                        if detailControl != nil, record.edits.beyondCap >= 100_000 { detailFailure = .recordLimit; return false }
                    }
                    return true
                }
                // A command Codex ran (T91): every one from 0.149 on, direct or from the `exec` tool's JavaScript.
                if itemType == "CommandExecution",
                   let executed = completedItem.flatMap(CodexCommands.executed) ?? itemData.flatMap({ CodexCommands.executed(itemData: $0) }) {
                    let at = selectedTimestamp ?? ClaudeTranscripts.timestamp(in: line)
                    if inCopiedPrefix, let limit = copiedLimit, let at, at > limit { inCopiedPrefix = false }
                    guard !inCopiedPrefix, !inChildReplay else { return true }
                    acted(at)
                    record.noteCodexExecution(executed, project: cwd, at: at, line: lineIndex)
                    return true
                }
                if JSONL.contains(line, "\"session_meta\""), let d = inspected ?? JSONL.object(line),
                   d.string("type") == "session_meta", let p = d.dict("payload") {
                    guard !sawSessionMeta else { return true }
                    sawSessionMeta = true
                    if let c = p.string("cwd"), !c.isEmpty { cwd = c }
                    if let ts = p.string("timestamp"), let dt = ClaudeTranscripts.date(ts) { started = dt }
                    return true
                }
                // `turn_context` carries the model and — on 387 of this Mac's 400 most recent rollouts — the
                // reasoning effort the turn actually ran with, which is the switch `config.toml` only claims.
                if JSONL.contains(line, "\"turn_context\""), let d = inspected ?? JSONL.object(line),
                   d.string("type") == "turn_context", let p = d.dict("payload") {
                    model = p.string("model") ?? model
                    leavesCopiedPrefix(d)
                    if !inCopiedPrefix, let c = p.string("cwd")?.nonEmpty { turnCwd = c }
                    // A parent's level, replayed, is not a level the child ran at: counted, it gave the Switches row's
                    // spawned threads their parents' `xhigh` beside their own `low`.
                    if !inCopiedPrefix, let e = p.string("effort")?.nonEmpty {
                        let turn = p.string("turn_id")?.nonEmpty
                        if !inChildReplay { if turn.map({ effortTurns.insert($0).inserted }) ?? true { effortByLevel[e, default: 0] += 1 } }
                        else if let turn { replayedEfforts[turn] = e }
                    }
                    return true
                }
                if JSONL.contains(line, "\"response_item\""), let d = inspected ?? JSONL.object(line),
                   d.string("type") == "response_item", let p = d.dict("payload") {
                    leavesCopiedPrefix(d)
                    if inCopiedPrefix { return true }
                    let type = p.string("type") ?? ""
                    if type == "function_call" || type == "custom_tool_call" {
                        var name = p.string("name") ?? "?"
                        // Current Codex writes MCP calls as `name: "js", namespace: "mcp__<server>"`; the older
                        // `mcp__<server>__<tool>` name is kept for rollouts that still use it.
                        if let ns = p.string("namespace"), ns.hasPrefix("mcp__"), !name.hasPrefix("mcp__") { name = "\(ns)__\(name)" }
                        if name.hasPrefix("mcp__") == false, name.contains("__"), let server = name.split(separator: "__").first { name = "mcp__\(server)__" + name.split(separator: "__").dropFirst().joined(separator: "__") }
                        if let id = p.string("call_id") { callNames[id] = name }
                        // Not a parent's call replayed into a spawned child: the call, the run it spawned and the
                        // command it ran are the parent's, counted in the parent's own rollout. Counted here as
                        // well, every child that replayed the history charged the parent's MCP calls, errors and
                        // spawns once more — while its commands, read from the same records, already were not.
                        guard !inChildReplay else { return true }
                        toolCalls[name, default: 0] += 1
                        if name == "spawn_agent" || name == "spawn_agents_on_csv", let args = p.string("arguments"), !JSONC.nestsTooDeep(Data(args.utf8)), let j = try? JSONSerialization.jsonObject(with: Data(args.utf8)) as? [String: Any], let a = j.string("agent_type") ?? j.string("agent") ?? j.string("task_name") { agents[a, default: 0] += 1 }
                        // What it was asked to run (T91), for a rollout old enough to have no `CommandExecution` items.
                        let at = selectedTimestamp ?? ClaudeTranscripts.date(d.string("timestamp"))
                        acted(at)
                        if let command = CodexCommands.command(p) {
                            record.noteCodexCall(command.text, cwd: command.workdir ?? turnCwd ?? cwd, project: cwd, at: at, line: lineIndex, named: false)
                        } else if let named = CodexCommands.named(p) {
                            for text in named { record.noteCodexCall(text, cwd: turnCwd ?? cwd, project: cwd, at: at, line: lineIndex, named: true) }
                        }
                    } else if type == "function_call_output" || type == "custom_tool_call_output" {
                        guard !inChildReplay else { return true }
                        acted(selectedTimestamp ?? ClaudeTranscripts.date(d.string("timestamp")))
                        let callID = p.string("call_id")
                        let name = callID.flatMap { callNames[$0] } ?? "unknown"
                        // The output text itself. `line.count` also counted the record envelope and the JSON
                        // escaping of the payload, which inflated each tool by a different amount.
                        //
                        // `output` is a bare string on older rollouts and a list of `{type, text}` parts on
                        // newer ones — 897 of 963 outputs on this Mac are lists. Reading only the string form
                        // charged those tools nothing at all, which is worse than the envelope it replaced.
                        let out = Self.outputText(p["output"])
                        toolResultChars[name, default: 0] += out.count
                        if !out.isEmpty {
                            toolResultCount[name, default: 0] += 1
                            toolResultMaxChars[name] = Swift.max(toolResultMaxChars[name] ?? 0, out.count)
                        }
                        for size in Self.outputImages(p["output"]) {
                            toolResultImages[name, default: 0] += 1
                            if let size {
                                toolResultImageTokens[name, default: 0] += TokenEstimator.imageTokens(width: size.width, height: size.height)
                            } else {
                                toolResultImageTokens[name, default: 0] += TokenEstimator.imageTokensWhenUnknown
                                imagesWithoutDimensions += 1
                            }
                        }
                        // On older rollouts without completions, the output text can be the only evidence of failure.
                        if !out.isEmpty {
                            let head = out.prefix(160).lowercased()
                            let timedOut = head.contains("timed out") || head.contains("timeout")
                            if let callID, name.hasPrefix("mcp__"), timedOut || head.hasPrefix("error") || head.contains("\"error\"") || head.contains("mcp error") {
                                mcpOutputFailures[callID] = timedOut || mcpOutputFailures[callID] == true
                            }
                        }
                    } else if type == "message" {
                        if p.string("role") == "assistant" {
                            // A parent's reply, replayed, is neither the child's turn nor its reply.
                            if !inChildReplay {
                                turns += 1
                                acted(selectedTimestamp ?? ClaudeTranscripts.date(d.string("timestamp")))
                                record.noteCodexReply(line: lineIndex)
                            }
                        }
                        else if p.string("role") == "user", rolloutUserTexts.count < userTextLimit || JSONL.contains(line, "user_goal") {
                            let text = Self.outputText(p["content"])
                            // A goal set with `/goal` is a prompt; it has no `UserMessage` event (`userGoal`).
                            if !inChildReplay, Self.userGoal(text) != nil {
                                userMessages += 1
                                record.lastPromptAt = ClaudeTranscripts.date(d.string("timestamp"))
                                if let at = record.lastPromptAt { ended = max(ended, at); acted(at) }
                            }
                            if rolloutUserTexts.count < userTextLimit, !text.isEmpty { countOpening(text); rolloutUserTexts.append(String(text.prefix(20_000))) }
                        }
                    }
                    return true
                }
                if JSONL.contains(line, "\"user_message\""), let d = JSONL.object(line), let p = d["payload"] as? [String: Any], p.string("type") == "user_message" {
                    leavesCopiedPrefix(d)
                    if inCopiedPrefix { return true }
                    // A child's replay holds its parent's prompts: not prompts of this thread's, and counted, a child that
                    // was asked nothing showed its parent's. The texts are kept until the boundary sets them aside.
                    if !inChildReplay { userMessages += 1; record.lastPromptAt = ClaudeTranscripts.date(d.string("timestamp")) }
                    if rolloutUserTexts.count < userTextLimit, let m = p.string("message"), !m.isEmpty {
                        countOpening(m)
                        rolloutUserTexts.append(String(m.prefix(20_000)))
                    }
                    if let ts = d.string("timestamp"), let dt = ClaudeTranscripts.date(ts) { ended = max(ended, dt); if !inChildReplay { acted(dt) } }
                    return true
                }
                // The same turn as newer builds write it: an `item_completed` event whose item is a `UserMessage`. All 1,636
                // rollouts on this Mac that hold a user turn back to 2025-09 use this form and none has a `user_message` event,
                // so every Codex session was indexed with 0 prompts beside its turns.
                if JSONL.contains(line, "\"UserMessage\""), let d = JSONL.object(line), d.string("type") == "event_msg",
                   let p = d["payload"] as? [String: Any], p.string("type") == "item_completed", p.dict("item")?.string("type") == "UserMessage" {
                    leavesCopiedPrefix(d)
                    if inCopiedPrefix || inChildReplay { return true }
                    userMessages += 1
                    record.lastPromptAt = ClaudeTranscripts.date(d.string("timestamp"))
                    if rolloutUserTexts.count < userTextLimit, let item = p.dict("item") {
                        let text = Self.outputText(item["content"])
                        if !text.isEmpty { countOpening(text); rolloutUserTexts.append(String(text.prefix(20_000))) }
                    }
                    if let ts = d.string("timestamp"), let dt = ClaudeTranscripts.date(ts) { ended = max(ended, dt); acted(dt) }
                    return true
                }
                // Older builds record the level once, when the thread's settings are applied. Used only when
                // no turn recorded one of its own, and then as a single observation rather than a per-turn
                // count. Tested last on purpose: it appears at most once per rollout while `response_item`
                // matches most of the lines, and a probe ahead of that one scans every line's whole buffer
                // for a needle it will almost never find.
                if JSONL.contains(line, "\"thread_settings_applied\""), let d = JSONL.object(line), let p = d["payload"] as? [String: Any],
                   let settings = p["thread_settings"] as? [String: Any] {
                    if let e = settings.string("reasoning_effort")?.nonEmpty { threadSettingsEffort = e }
                    // Only when the event names a tier: one that leaves it out has not changed it.
                    if let tier = settings.string("service_tier")?.nonEmpty { fastTier = Self.isFastTier(tier) }
                }
                return true
            }
            if fullParse {
                if let control = detailControl {
                    let outcome = JSONL.boundedLines(at: url, control: control, handler)
                    if outcome == .complete, lineIndex == 0 { detailFailure = .malformedRecord(1) }
                    fullyParsed = outcome == .complete && detailFailure == nil
                    if outcome == .oversizedRecord { detailFailure = .oversizedRecord }
                } else { fullyParsed = JSONL.forEachLine(at: url, handler) }
                if !fullyParsed { readFailed = true }
            } else if let tail = JSONL.tail(of: url, bytes: tailBytes) {
                // An oversized child or fork can end inside the history it inherited, and its replayed `rate_limits`
                // are the parent's readings under the child's time. `harvestCodex` cuts the same tail at this
                // boundary; the samples this read collects are recorded first, and kept every one of them.
                let ownFrom = Self.replayLimit(firstLine: head).map { Self.replayedPrefixEnd(in: tail, limit: $0) } ?? tail.startIndex
                JSONL.forEachLine(in: tail) { line in
                    tailReplayed = line.startIndex < ownFrom
                    _ = handler(line)
                    return true
                }
            } else {
                readFailed = true
            }
            // Direct calls carry the same id on the response item. Calls nested inside exec can have
            // only the native completion. Their raw results reached the script; only its emitted output
            // is model-visible and the outer tool already accounts for that.
            // A direct call can fail with neutral output or no output at all. Its native completion
            // still records that failure. Merge by call ID regardless of which record arrived first.
            for (id, completion) in mcpCompletions {
                let tool = callNames[id] ?? completion.tool
                if callNames[id] == nil { toolCalls[tool, default: 0] += 1 }
                if completion.failed == true { toolErrors[tool, default: 0] += 1 }
            }
            // A successful call can return documentation about errors or timeout settings. Only use
            // the text as failure evidence when the client didn't record an outcome.
            for (id, timedOut) in mcpOutputFailures {
                guard let tool = callNames[id], mcpCompletions[id]?.failed != false else { continue }
                if mcpCompletions[id]?.failed == nil { toolErrors[tool, default: 0] += 1 }
                if timedOut { toolTimeouts[tool, default: 0] += 1 }
            }
            var ownCounter = false
            if let tc = lastTokenCount, let p = tc["payload"] as? [String: Any], let info = p["info"] as? [String: Any] {
                if let tot = info["total_token_usage"] as? [String: Any] {
                    counterRead = true
                    // `total_token_usage` is cumulative over the thread's whole log, which for a legacy-mode
                    // child includes the parent history it replayed at start-up. Charge only what it added.
                    var base = ReplayBaseline()
                    // A user fork too. Codex copies the source's items into the fork's rollout, `token_count`
                    // events included, and seeds the fork's counter from the last of them, so without the
                    // baseline a fork was charged everything its source had spent before it was made.
                    if parentThreadId != nil || forkedFromId != nil, let m = metaTimestamp {
                        base = replayBaseline(rollout: url, metaTimestamp: m, seededFork: forkedFromId != nil && parentThreadId == nil,
                                              detailControl: detailControl)
                        if base.readFailed {
                            readFailed = true
                            fullyParsed = false
                        }
                    }
                    ownCounter = counters.count > base.events
                    // The segments Codex closed by starting the counter again, when the whole rollout was read.
                    let earlier = restarts(counters, afterReplayedPrefix: base.events)
                    // The context the thread started at is its own first reading, not its parent's. The copied-
                    // prefix walk above only knows a fork's prefix; a spawned child's replay opened with the
                    // parent's first counter (24,901 against the child's own 32,403 in one rollout here).
                    if fullParse, base.events > 0 {
                        firstContext = counterInputs.dropFirst(base.events).first { $0 > 0 }
                    }
                    let input = max(0, TokenUsage.count(tot.int("input_tokens")) + earlier.input - base.input)
                    let cached = max(0, TokenUsage.count(tot.int("cached_input_tokens")) + earlier.cached - base.cached)
                    let output = max(0, TokenUsage.count(tot.int("output_tokens")) + earlier.output - base.output)
                    replayed = base.input + base.output
                    usage = TokenUsage(input: max(0, input - cached), output: output, cacheRead: cached, cacheWrite5m: 0, cacheWrite1h: 0,
                                       reasoning: max(0, TokenUsage.count(tot.int("reasoning_output_tokens")) + earlier.reasoning - base.reasoning))
                    // Only the thread's own requests: a replayed prefix is the parent's, and was billed — at
                    // whatever tier the parent ran — to the parent.
                    //
                    // A counter Codex sent again unchanged is not another request: counted, it put an extra Fast
                    // request in 184 of 400 rollouts here and moved the Fast share of one thread's tokens by a third
                    // (review, 2026-10-04). `RequestTimeline.buildCodex` skips the same repeats, from the thread's
                    // own first counter on.
                    if fullyParsed {
                        var own: [OwnRequest] = []
                        let readings = min(counters.count, counterOwn.count)
                        for i in stride(from: base.events, to: readings, by: 1)
                            where i == base.events || counters[i] != counters[i - 1] { own.append(counterOwn[i]) }
                        fast = Self.fastTierShare(own, of: usage)
                        spendByModel = Self.modelSpend(counters, models: counterModels, requests: counterOwn, baseline: base)
                    }
                }
                if let ts = tc.string("timestamp"), let dt = ClaudeTranscripts.date(ts) {
                    ended = max(ended, dt)
                    // Only a counter of the thread's own: a fork's or child's last can be one it copied.
                    if ownCounter { acted(dt) }
                }
            }
        }
        // Read in full, the rollout says when the thread last acted; Codex's own `updated_at` is used only without it.
        if fullyParsed, let ownActivity { ended = max(started, ownActivity) }
        // A tail that held no counter is not a rollout without one. A last record larger than the tail — a
        // screenshot's tool output — pushes every counter out of it, and the stand-in below then booked the thread's
        // whole cumulative total as uncached input: $500 for a thread of mostly cache reads that cost $73 read whole.
        // So such a rollout is read once more, in full.
        if exists, !fullyParsed, !counterRead, !readFailed, readInFull == nil, t.tokensUsed > 0 {
            return indexed(t, readInFull: true, detailControl: detailControl)
        }
        // The state database's `tokens_used` stands in only where the rollout gave no counter to read. It is the
        // thread's final cumulative total — replayed parent history included — so standing it in for a counter
        // that was read and netted to zero booked 14.0 billion input tokens no request spent on this Mac.
        // Nor for a thread whose rollout says it inherited history — a spawned child that names its parent, or a
        // fork — where that total is mostly what the parent spent: standing it in charged the child the parent's
        // whole history as its own uncached input.
        let inheritsHistory = parentThreadId != nil || forkedFromId != nil
        if !counterRead && usage.total == 0 && t.tokensUsed > 0 && !inheritsHistory { usage.input = TokenUsage.count(t.tokensUsed) }
        // Codex's compaction requests are in no counter Herdway read: `total_token_usage` runs on from the turn before
        // the compaction, and the compaction's own request is reported only in the `compacted` record (T95). Added as
        // a part of its own, so the inspector can say how much of the total it is.
        let compactionUsage = fullyParsed && counterRead ? record.compactionUsage : TokenUsage()
        usage += compactionUsage
        // Not for a user fork: its first request carries the whole conversation it was copied from, which is not what
        // Codex loaded before its first prompt — the rule Claude Code's branches already follow (`copiedRecords`).
        // Counted, it sat in the project's startup median and could be "the next session" after a change (T75).
        if forkedFromId != nil && parentThreadId == nil { firstContext = nil }
        var cost = model.flatMap { Pricing.cost(model: $0, input: usage.input, output: usage.output, cacheRead: usage.cacheRead, cacheWrite5m: 0, cacheWrite1h: 0) }
        // The Fast tier at its API price: "Fast mode is priced at 2x the applicable rates" (OpenAI's GPT-6 model pages,
        // read 2026-10-02; "Priority processing was renamed Fast mode on July 30, 2026"). Its share of the thread is
        // priced once more on top of the standard estimate. 24 % of this Mac's `gpt-5.6-sol` requests over 60 days ran
        // in it (23,906 of 100,912), and were estimated at half their API price before this.
        if let share = fast?.usage, let standard = cost,
           let extra = model.flatMap({ Pricing.cost(model: $0, input: share.input, output: share.output, cacheRead: share.cacheRead, cacheWrite5m: 0, cacheWrite1h: 0) }) {
            cost = standard + extra
        }
        var modelCounts: [String: Int] = [:]
        if let spendByModel, usage.total > 0 {
            // Do not invent prices for inconsistent counters, or for spend whose model was not recorded.
            // This also keeps a known final model from pricing earlier requests on an unknown model.
            let attributed = spendByModel.values.reduce(TokenUsage()) { $0 + $1.usage } + compactionUsage
            var priced: Double? = attributed == usage ? 0 : nil
            for name in Set(spendByModel.keys).union(compactionsByModel.keys).sorted() {
                let spend = spendByModel[name] ?? ModelSpend()
                let compacted = compactionsByModel[name] ?? TokenUsage()
                let total = spend.usage + compacted
                if !name.isEmpty, total.total > 0 || !spend.requests.isEmpty {
                    modelCounts[name] = max(1, spend.requests.count)
                }
                guard total.total > 0 else { continue }
                guard let standard = Pricing.cost(model: name, input: total.input, output: total.output,
                                                 cacheRead: total.cacheRead, cacheWrite5m: 0, cacheWrite1h: 0) else {
                    priced = nil; continue
                }
                let share = Self.fastTierShare(spend.requests, of: spend.usage)?.usage ?? TokenUsage()
                let extra = Pricing.cost(model: name, input: share.input, output: share.output,
                                         cacheRead: share.cacheRead, cacheWrite5m: 0, cacheWrite1h: 0) ?? 0
                priced = priced.map { $0 + standard + extra }
            }
            cost = priced
        }
        // A thread with a parent is a child even when the state database did not label it one.
        let isChild = t.isSubagent || parentThreadId != nil
        // The rollout's own text is tried before the database's: `first_user_message` is stored truncated,
        // and a truncated envelope unwraps to less than the item it came from. A spawned child's database
        // fields can be copied from its parent. Use its own recorded request, explicit name or agent identity;
        // when only the tail was read, do not invent a first prompt from those inherited fields.
        let stored = isChild ? [] : [t.title, t.preview, t.firstUserMessage]
        let candidates = rolloutUserTexts + (isChild ? [] : [t.firstUserMessage, t.title, t.preview])
        let firstPrompt = candidates.lazy.compactMap { requestBody($0).nonEmpty }.first ?? ""
        let title = Self.title(name: t.name, stored: stored,
                               fromRollout: firstPrompt, isSubagent: isChild,
                               agentRole: t.agentRole, agentNickname: t.agentNickname)
        var rec = SessionRecord(agent: .codex, sessionId: t.id, projectPath: cwd, title: title, firstPrompt: firstPrompt, startedAt: started, endedAt: ended,
                             models: modelCounts.isEmpty ? model.map { [$0] } ?? [] : ModelRanking.ranked(modelCounts),
                             usage: usage, costEstimate: cost, turns: turns, userMessages: userMessages, toolCalls: toolCalls,
                             toolResultChars: toolResultChars, skillsInvoked: [:], agentsSpawned: agents, commandsInvoked: [:], firstTurnContextTokens: firstContext,
                             lastContextTokens: lastContext, contextWindow: window, transcriptPath: t.rolloutPath, transcriptBytes: exists ? FS.fileSize(url) : 0,
                             cliVersion: t.cliVersion, gitBranch: t.gitBranch, isSubagent: isChild, source: t.source, resumeCommand: isChild ? nil : "codex resume \(Shell.quote(t.id))",
                             toolErrors: toolErrors, toolTimeouts: toolTimeouts,
                             toolResultImages: toolResultImages, toolResultImageTokens: toolResultImageTokens, imagesWithoutDimensions: imagesWithoutDimensions)
        rec.firstPromptCharacters = fullyParsed ? firstPromptCharacters : nil
        memoryActivity.apply(to: &rec, full: fullyParsed, fallbackHost: t.originator)
        rec.resumeDirectorySource = .recorded
        rec.usageAvailability = counterRead ? .complete : (t.tokensUsed > 0 && !inheritsHistory ? .totalOnly : .absent)
        rec.parentSessionId = parentThreadId
        rec.branchedFrom = forkedFromId.flatMap { $0.nonEmpty }.map { SessionOrigin(agent: .codex, sessionID: $0) }
        rec.agentType = threadKind
        rec.fastTierRequests = fast?.requests
        rec.replayedTokens = replayed
        // Counts only, no calibration pairs: Codex records a cumulative counter per thread rather than a
        // per-request context, so the delta a single tool result cost cannot be recovered from a rollout.
        // Codex tools therefore convert at the overall ratio, which the label says.
        rec.toolResultCount = toolResultCount
        rec.toolResultMaxChars = toolResultMaxChars
        // A thread-wide setting is one observation, not a per-turn count: it says the level the thread was
        // started with and nothing about whether it changed. Codex's own state database carries the same
        // thing for threads whose rollout was never read in full, which is most of them past 14 days.
        if effortByLevel.isEmpty, let e = threadSettingsEffort ?? t.reasoningEffort {
            effortByLevel[e] = 1
            rec.effortIsThreadWide = true
        }
        rec.effortByLevel = effortByLevel
        rec.transcriptFullyParsed = fullyParsed
        // A rollout read from its tail, or one whose read failed, carries no account of its endings, commands or
        // compactions — nil, which every surface says as "not read", never as none.
        if fullyParsed {
            record.compactionUsage = compactionUsage
            record.apply(to: &rec, agent: .codex)
        }
        return (rec, quota.samples, readFailed, detailFailure)
    }
}

// MARK: - The two stores that are databases

/// Where the agents that keep every session in one database keep it. Their records carry `db:<agent>:<id>`
/// rather than a path, so the index reads these files and Reveal in Finder selects them, and both ask here.
enum SessionStores {
    static var openCodeDatabase: URL { FS.home.appending(path: ".local/share/opencode/opencode.db") }
    static var copilotDatabase: URL { AgentKind.copilot.homeDirectory.appending(path: "session-store.db") }
}

// MARK: - OpenCode

enum OpenCodeSessionsReader {
    static func sessions(db: URL, cutoff: Date) -> (rows: [SessionRecord], depth: StoreDepth) {
        var depth = StoreDepth()
        for r in SQLite.query(path: db.path, sql: "SELECT MIN(time_created) AS oldest, SUM(CASE WHEN time_updated < CAST(? AS INTEGER) THEN 1 ELSE 0 END) AS outside FROM session",
                              binds: [String(Int(cutoff.timeIntervalSince1970 * 1000))]) {
            if let o = r["oldest"] as? Int, o > 0 { depth.note(Date(timeIntervalSince1970: Double(o) / 1000)) }
            depth.outsideWindow = (r["outside"] as? Int) ?? 0
        }
        // `read`, not `query`: OpenCode keeps everything in this one file, so a refusal here is the difference
        // between "you have run no OpenCode sessions" and "Herdway could not open the database that holds
        // them" — and the first of those is a sentence Herdway has no business printing about the second.
        let rows: [[String: Any]]
        switch SQLite.answer(columns: ["id", "directory", "title", "time_created", "time_updated", "model", "agent", "cost", "tokens_input", "tokens_output",
                                       "tokens_reasoning", "tokens_cache_read", "tokens_cache_write", "parent_id", "version"], required: ["id", "time_created", "time_updated"],
                             from: "session", path: db.path, tail: "WHERE time_updated >= ? ORDER BY time_updated DESC",
                             binds: [String(Int(cutoff.timeIntervalSince1970 * 1000))]).result {
        case .success(let r): rows = r
        case .failure(let f):
            depth.degraded = "OpenCode's session database \(f.clause), so no OpenCode session could be read. Quit OpenCode and rescan."
            return ([], depth)
        }
        return (rows.compactMap { r -> SessionRecord? in
            guard let id = r["id"] as? String else { return nil }
            let created = Date(timeIntervalSince1970: Double((r["time_created"] as? Int) ?? 0) / 1000)
            let updated = Date(timeIntervalSince1970: Double((r["time_updated"] as? Int) ?? 0) / 1000)
            // `tokens_output` leaves reasoning out and `model` is a JSON object: see `OpenCodeSessionRow`.
            let version = r["version"] as? String
            let (usage, availability) = OpenCodeSessionRow.usage(input: r["tokens_input"] as? Int, output: r["tokens_output"] as? Int,
                                                                 reasoning: r["tokens_reasoning"] as? Int, cacheRead: r["tokens_cache_read"] as? Int,
                                                                 cacheWrite: r["tokens_cache_write"] as? Int, version: version)
            let model = OpenCodeSessionRow.modelName(r["model"])
            // `parent_id` is the session that spawned this one. It was read only to set `isSubagent`, so the
            // record claimed to be a spawned run while `isChild` — which every roll-up, the quota attribution
            // and the Sessions filter go by — stayed false: a child was listed as a session of its own, its
            // tokens were never folded into its parent, and the quota card called it a run whose session
            // started before the window.
            let parent = (r["parent_id"] as? String)?.nonEmpty
            // A REAL column can hold ±∞, which the cache cannot encode (see `vendorCost`): no cost rather than no cache.
            let cost = (r["cost"] as? Double).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            var rec = SessionRecord(agent: .opencode, sessionId: id, projectPath: (r["directory"] as? String) ?? "", title: (r["title"] as? String) ?? "", firstPrompt: "",
                                 startedAt: created, endedAt: updated, models: model.map { [$0] } ?? [], usage: usage, costEstimate: cost, turns: 0, userMessages: 0,
                                 toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                                 contextWindow: nil, transcriptPath: "db:opencode:\(id)", transcriptBytes: 0, cliVersion: version, gitBranch: nil, isSubagent: parent != nil,
                                 source: r["agent"] as? String, resumeCommand: parent == nil ? "opencode --session \(Shell.quote(id))" : nil)
            rec.resumeDirectorySource = .recorded
            // A missing column is not a measurement of zero; reasoning is part of output, so it is not required.
            rec.usageAvailability = availability
            rec.parentSessionId = parent
            return rec
        }, depth)
    }
}

// MARK: - Copilot CLI

enum CopilotSessions {
    private static let sqliteDate: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; f.timeZone = TimeZone(identifier: "UTC"); f.locale = Locale(identifier: "en_US_POSIX"); return f }()
    /// A date as Copilot CLI writes one anywhere: ISO 8601 with or without fractional seconds, SQLite's
    /// `datetime('now')`, or epoch seconds or milliseconds.
    static func parseDate(_ value: Any?) -> Date? {
        if let v = value as? Int { return Date(timeIntervalSince1970: v > 1_000_000_000_000 ? Double(v) / 1000 : Double(v)) }
        guard let s = value as? String, !s.isEmpty else { return nil }
        return QuotaReader.parseISO8601(s) ?? sqliteDate.date(from: s)
    }

    /// The names a session's start and last activity have had across builds of the store, in the order tried.
    static let startedColumns = ["created_at", "createdAt", "started_at", "start_time"]
    static let endedColumns = ["updated_at", "updatedAt", "last_active", "modified_at", "end_time"]

    /// Per-call usage rows (1.0.69+), summed per session and model. See `CopilotUsage` for the columns and why
    /// they are preferred.
    ///
    /// Each row's input is split in SQL, before it is summed: `input_tokens` holds the whole prompt, so the
    /// uncached part is what is left after the cache reads and writes — unless the row's caches exceed its input,
    /// which only an input that already left them out can explain. `COUNT(column)` beside each sum says whether
    /// every row carried that counter, because a NULL is no measurement of zero. Every column read here is in the
    /// table from its first version (1.0.69 runtime.node DDL); later builds only add `copilot_usage_model` and
    /// `output_ttft_ms`.
    struct UsageRows: Sendable {
        var byModel: [String: CopilotModelCounts] = [:]
        var firstAt: Date?
    }

    static func usageRows(db: URL) -> [String: UsageRows] {
        let sql = """
            SELECT session_id, model, COUNT(*) AS requests,
              SUM(CASE WHEN input_tokens IS NULL THEN 0
                       WHEN input_tokens >= COALESCE(cache_read_tokens, 0) + COALESCE(cache_write_tokens, 0)
                       THEN input_tokens - COALESCE(cache_read_tokens, 0) - COALESCE(cache_write_tokens, 0)
                       ELSE input_tokens END) AS uncached, COUNT(input_tokens) AS input_n,
              SUM(COALESCE(output_tokens, 0)) AS output, COUNT(output_tokens) AS output_n,
              SUM(COALESCE(cache_read_tokens, 0)) AS cache_read, COUNT(cache_read_tokens) AS cache_read_n,
              SUM(COALESCE(cache_write_tokens, 0)) AS cache_write, COUNT(cache_write_tokens) AS cache_write_n,
              SUM(COALESCE(reasoning_tokens, 0)) AS reasoning, COUNT(reasoning_tokens) AS reasoning_n,
              MIN(created_at) AS first_at
            FROM assistant_usage_events GROUP BY session_id, model
            """
        var out: [String: UsageRows] = [:]
        for r in SQLite.query(path: db.path, sql: sql) {
            guard let id = r["session_id"] as? String, let model = r["model"] as? String else { continue }
            let requests = (r["requests"] as? Int) ?? 0
            var observed = Set<UsageAvailability.Counter>()
            if (r["input_n"] as? Int) == requests { observed.insert(.input) }
            if (r["output_n"] as? Int) == requests { observed.insert(.output) }
            if (r["cache_read_n"] as? Int) == requests { observed.insert(.cacheRead) }
            if (r["cache_write_n"] as? Int) == requests { observed.insert(.cacheWrite) }
            if ((r["reasoning_n"] as? Int) ?? 0) > 0 { observed.insert(.reasoning) }
            let counts = CopilotModelCounts(requests: requests, input: TokenUsage.count(r["uncached"] as? Int), output: TokenUsage.count(r["output"] as? Int),
                                            cacheRead: TokenUsage.count(r["cache_read"] as? Int), cacheWrite: TokenUsage.count(r["cache_write"] as? Int),
                                            reasoning: TokenUsage.count(r["reasoning"] as? Int), observed: observed)
            var entry = out[id] ?? UsageRows()
            entry.byModel[model] = entry.byModel[model].map { $0 + counts } ?? counts
            if let at = parseDate(r["first_at"]) { entry.firstAt = min(entry.firstAt ?? at, at) }
            out[id] = entry
        }
        return out
    }

    /// Sessions inside the window, and how many rows the store holds in total. The two are different questions:
    /// a store full of sessions older than the window is not an unreadable store.
    ///
    /// Token usage was never read: every Copilot session said "not recorded" while the store beside it (1.0.69+)
    /// and each session's event log (0.0.422+) held it. `stateRoot` is `session-state/` beside the store, where
    /// the CLI keeps both under its home folder (1.0.91 app.js lists `session-state` and `session-store.db`
    /// together as the state it migrates).
    static func sessions(db: URL, cutoff: Date, stateRoot: URL? = nil) -> (inWindow: [SessionRecord], storeRows: Int, depth: StoreDepth) {
        let stateRoot = stateRoot ?? db.deletingLastPathComponent().appending(path: "session-state")
        // Summed, not `uniqueKeysWithValues`: SQLite groups by bytes and Swift compares strings canonically, so two ids
        // that differ only in normalisation ("é" composed and decomposed) are two groups there and one key here, and
        // the unique-keys initialiser traps on the second — on every scan, for as long as the store holds the pair.
        let turnCounts: [String: Int] = Dictionary(SQLite.query(path: db.path, sql: "SELECT session_id, COUNT(*) AS n FROM turns GROUP BY session_id").compactMap { r -> (String, Int)? in
            guard let id = r["session_id"] as? String, let n = r["n"] as? Int else { return nil }
            return (id, n)
        }, uniquingKeysWith: +)
        // `read` for the listing, because a database that will not open names no tables either, and "Copilot
        // CLI has recorded nothing" would then be Herdway's own failure printed as the agent's.
        func degraded(_ f: SQLite.ReadFailure) -> StoreDepth {
            var d = StoreDepth()
            d.degraded = "Copilot CLI's session database \(f.clause), so no Copilot session could be read. Quit Copilot CLI and rescan."
            return d
        }
        let tables: [String]
        switch SQLite.read(path: db.path, sql: "SELECT name FROM sqlite_master WHERE type='table'") {
        case .success(let r): tables = r.compactMap { $0["name"] as? String }
        case .failure(let f): return ([], 0, degraded(f))
        }
        guard let table = tables.first(where: { $0.lowercased().contains("session") }) else { return ([], 0, StoreDepth()) }
        let usageRows = tables.contains("assistant_usage_events") ? Self.usageRows(db: db) : [:]
        // Newest first, so a store past the cap loses its oldest rows rather than an arbitrary subset — by the
        // first date column this build of the store has, from the same names `date` below reads. Keyed on
        // `updated_at` alone, a store that spells it `updatedAt` was read unordered, and SQLite hands back the
        // oldest 5,000: the rows inside the history window were the ones the cap dropped.
        let quotedTable = "\"\(table.replacingOccurrences(of: "\"", with: "\"\""))\""
        let columns = Set(SQLite.query(path: db.path, sql: "PRAGMA table_info(\(quotedTable))").compactMap { $0["name"] as? String })
        let orderColumn = Self.endedColumns.first(where: columns.contains) ?? Self.startedColumns.first(where: columns.contains)
        // `read`, like the listing above and like both other stores. Opening the file and reading its schema
        // is not the same act as reading the rows — a second open, a second lock, a second chance to be busy
        // or to meet a damaged page — and `query` answers a row read that stopped part-way exactly as it
        // answers an empty table. Since the prune stopped exempting `db:` paths, that emptiness is not merely
        // a smaller number: every cached Copilot session is dropped from the index and from the saved cache,
        // under a coverage note ("Store present but no readable sessions") that describes the store rather
        // than the failure. This is the case `SQLite.ReadFailure` was written for.
        let rows: [[String: Any]]
        switch SQLite.read(path: db.path, sql: "SELECT * FROM \(quotedTable)" + (orderColumn.map { " ORDER BY \"\($0)\" DESC" } ?? "") + " LIMIT 5000") {
        case .success(let r): rows = r
        case .failure(let f): return ([], 0, degraded(f))
        }
        // The rows outside the window are already in hand, so the depth is counted here rather than queried:
        // the column that carries a session's date is not the same in every build of the store, which is why
        // `date` below tries several names.
        var depth = StoreDepth()
        var out: [SessionRecord] = []
        for r in rows {
            let id = (r["id"] as? String) ?? (r["session_id"] as? String) ?? (r["sessionId"] as? String)
            guard let id else { continue }
            func date(_ keys: [String]) -> Date? {
                for k in keys {
                    if let v = r[k] as? Int { return Date(timeIntervalSince1970: v > 1_000_000_000_000 ? Double(v) / 1000 : Double(v)) }
                    if let s = r[k] as? String { if let d = Self.parseDate(s) { return d } }
                }
                return nil
            }
            let started = date(startedColumns)
            let ended = date(endedColumns) ?? started
            depth.note(started ?? ended)
            if let e = ended, e < cutoff { depth.outsideWindow += 1; continue }
            let cwd = (r["cwd"] as? String) ?? (r["working_directory"] as? String) ?? (r["workspace"] as? String) ?? ""
            let title = (r["summary"] as? String) ?? (r["title"] as? String) ?? (r["name"] as? String) ?? ""
            // The session's log is found by its id; an id that could step out of `session-state/` is not looked up.
            let safeId = !id.isEmpty && !id.contains("/") && id != "." && id != ".."
            let log = safeId ? CopilotEventLog.url(stateRoot: stateRoot, sessionId: id).flatMap { CopilotEventLogMemo.shared.log(at: $0) } : nil
            let spent = CopilotUsage.combine(rows: usageRows[id]?.byModel, firstRowAt: usageRows[id]?.firstAt, log: log)
            let models = ModelRanking.ranked(spent.requestsByModel)
            // Priced model by model at public API rates, as every reader prices; one model with no price leaves
            // the session unpriced. Copilot's own ids for Claude models (`claude-opus-4.7`) are not the API's
            // (`claude-opus-4-7`), and no row of `Pricing` is guessed onto them, so those sessions read "n/a".
            var cost: Double? = spent.byModel.isEmpty ? nil : 0
            // By name, so the sum is added in the same order on every launch.
            for (model, counts) in spent.byModel.sorted(by: { $0.key < $1.key }) {
                let u = counts.usage
                guard let c = Pricing.cost(model: model, input: u.input, output: u.output, cacheRead: u.cacheRead, cacheWrite5m: u.cacheWrite5m, cacheWrite1h: 0) else {
                    if u.total > 0 { cost = nil; break }
                    continue
                }
                cost = cost.map { $0 + c }
            }
            var record = SessionRecord(agent: .copilot, sessionId: id, projectPath: cwd, title: title, firstPrompt: "", startedAt: started, endedAt: ended, models: models, usage: spent.usage,
                                     costEstimate: cost, turns: turnCounts[id] ?? 0, userMessages: turnCounts[id] ?? 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                                     firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil, transcriptPath: "db:copilot:\(id)", transcriptBytes: 0, cliVersion: log?.copilotVersion,
                                     gitBranch: nil, isSubagent: false, source: nil, resumeCommand: "copilot --resume \(Shell.quote(id))")
            record.resumeDirectorySource = .recorded
            record.usageAvailability = spent.availability
            out.append(record)
        }
        return (out, rows.count, depth)
    }
}


extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
