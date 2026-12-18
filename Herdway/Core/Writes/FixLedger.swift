import Foundation

/// One application of one fix: what it was for, what it wrote, and what the number was before it ran.
///
/// `before` is the value the last scan published — the number the user was looking at when they pressed the
/// button — not a re-measurement taken microseconds earlier. `after` is refreshed from the live scan on every
/// rebuild, so a restored card never shows a stale number.
struct FixRecord: Identifiable, Codable, Hashable, Sendable {
    enum Origin: Codable, Hashable, Sendable {
        case fix
        /// The restore of an earlier record. Its own writes are backed up too, so an undo can be undone.
        case undo(of: String)
    }

    var id: String
    var appliedAt: Date
    var origin: Origin = .fix
    var fixID: String
    var fixLabel: String
    /// What the fix did, so an undo can say why it cannot be undone in the fix's own terms.
    ///
    /// A default value is *not* what lets a ledger written before this field decode: Swift's synthesized
    /// `init(from:)` does not fall back to a property's default when the key is missing — it throws
    /// `keyNotFound`, and `FixLedger.load` then set the whole ledger aside as unreadable, so an upgrade lost
    /// every recorded fix and every Undo button on it. `init(from:)` below is what makes the claim true, and
    /// it is the same `decodeIfPresent` shape `Preferences.Stored` already uses for the same reason.
    var fixKind: FixKind = .reveal(path: "")
    var findingID: String?
    var findingTitle: String?
    var agent: AgentKind?
    /// The affected source paths, retained so a later failed read cannot turn a missing finding into success.
    var checkPaths: [String] = []
    var applyFinished = true
    var writes: [FileWrite]
    var metrics: [FixMetric]
    var before: [FixValue?]
    var after: [FixValue?]
    /// Set when this record has been restored, naming the record that did it.
    var undoneAt: Date?
    var undoneBy: String?
    /// Undo runs in reverse order. A partial restore leaves these trailing writes completed, so a retry
    /// skips them without losing the original journal or overwriting edits made after that restore.
    var undoneWriteCount: Int = 0
    /// For a change to what an agent loads at startup: where, and what its sessions started with before
    /// (T75). The first session after the change is set beside it; nil for every other kind of change.
    var startup: StartupWatch? = nil
    /// The sessions whose transcripts this change moved to the Trash, as the hours they ran. Their records leave the
    /// index with the files, and without these a quota rise across those hours would read as one this Mac's agent
    /// did not make (`LocalActivity`). Nil for every change that removed no transcript.
    var removedSessions: [RemovedSessionSpan]? = nil
    /// For an allow rule (T93): the prompts answered per session before it, and the next sessions after it. Nil for
    /// every other kind of change, and in a ledger written before the field existed.
    var prompts: PromptWatch? = nil
    /// Configuration verification is distinct from a native tool observation and survives relaunch.
    var capabilityReceipt: CapabilityChangeReceipt? = nil

    /// Tolerant decoding keeps ledgers from before newer fields, including partial Undo progress, readable.
    /// `encode(to:)` stays synthesized, so a row written now carries every key.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        appliedAt = try c.decode(Date.self, forKey: .appliedAt)
        origin = try c.decodeIfPresent(Origin.self, forKey: .origin) ?? .fix
        fixID = try c.decode(String.self, forKey: .fixID)
        fixLabel = try c.decode(String.self, forKey: .fixLabel)
        fixKind = try c.decodeIfPresent(FixKind.self, forKey: .fixKind) ?? .reveal(path: "")
        findingID = try c.decodeIfPresent(String.self, forKey: .findingID)
        findingTitle = try c.decodeIfPresent(String.self, forKey: .findingTitle)
        // An agent this build no longer knows (`gemini`, before Antigravity took its place) reads as none: the row, and
        // its Undo, stay.
        agent = (try? c.decodeIfPresent(AgentKind.self, forKey: .agent)) ?? nil
        checkPaths = try c.decodeIfPresent([String].self, forKey: .checkPaths) ?? []
        applyFinished = try c.decodeIfPresent(Bool.self, forKey: .applyFinished) ?? true
        writes = try c.decodeIfPresent([FileWrite].self, forKey: .writes) ?? []
        metrics = try c.decodeIfPresent([FixMetric].self, forKey: .metrics) ?? []
        before = try c.decodeIfPresent([FixValue?].self, forKey: .before) ?? []
        after = try c.decodeIfPresent([FixValue?].self, forKey: .after) ?? []
        undoneAt = try c.decodeIfPresent(Date.self, forKey: .undoneAt)
        undoneBy = try c.decodeIfPresent(String.self, forKey: .undoneBy)
        undoneWriteCount = try c.decodeIfPresent(Int.self, forKey: .undoneWriteCount) ?? 0
        // Leniently: a follow-up or a removed span that does not decode is lost on its own, never the whole ledger
        // with every Undo in it — which is what one undecodable field does to `FixLedger.load`.
        startup = (try? c.decodeIfPresent(StartupWatch.self, forKey: .startup)) ?? nil
        // Span by span, so a span of an agent this build no longer knows is the only one lost.
        removedSessions = (try? c.decodeIfPresent([LossyElement<RemovedSessionSpan>].self, forKey: .removedSessions))?.compactMap(\.value)
        prompts = (try? c.decodeIfPresent(PromptWatch.self, forKey: .prompts)) ?? nil
        capabilityReceipt = (try? c.decodeIfPresent(CapabilityChangeReceipt.self, forKey: .capabilityReceipt)) ?? nil
    }

    /// The memberwise initialiser, kept explicitly: declaring `init(from:)` above suppresses it.
    init(id: String, appliedAt: Date, origin: Origin = .fix, fixID: String, fixLabel: String,
         fixKind: FixKind = .reveal(path: ""), findingID: String?, findingTitle: String?, agent: AgentKind?,
         writes: [FileWrite], metrics: [FixMetric], before: [FixValue?], after: [FixValue?],
         undoneAt: Date? = nil, undoneBy: String? = nil, undoneWriteCount: Int = 0,
         checkPaths: [String] = [], applyFinished: Bool = true, startup: StartupWatch? = nil,
         removedSessions: [RemovedSessionSpan]? = nil, prompts: PromptWatch? = nil) {
        self.id = id; self.appliedAt = appliedAt; self.origin = origin; self.fixID = fixID
        self.fixLabel = fixLabel; self.fixKind = fixKind; self.findingID = findingID
        self.findingTitle = findingTitle; self.agent = agent; self.writes = writes; self.metrics = metrics
        self.before = before; self.after = after; self.undoneAt = undoneAt; self.undoneBy = undoneBy
        self.undoneWriteCount = undoneWriteCount
        self.checkPaths = checkPaths; self.applyFinished = applyFinished
        self.startup = startup
        self.removedSessions = removedSessions
        self.prompts = prompts
    }

    var isUndone: Bool { undoneAt != nil }
    /// Invalid persisted progress must refuse a restore, never form an unsafe slice or silently skip files.
    var writesPendingUndo: ArraySlice<FileWrite>? {
        guard undoneWriteCount >= 0, undoneWriteCount <= writes.count else { return nil }
        return writes.dropLast(undoneWriteCount)
    }
    /// Lines the card can draw: a metric with a `before`, excluding the bookkeeping one.
    var lineIndices: [Int] {
        metrics.indices.filter { metrics[$0].kind != .findingOpen && before.indices.contains($0) && before[$0] != nil }
    }

    /// The row one applied fix writes.
    ///
    /// A factory rather than the memberwise initialiser, because `fixKind` carries a default and the one site
    /// that built these rows never passed it: every record claimed to be a `.reveal`, and a fix that stopped a
    /// process or found its files already gone was reported on the Backups card as "this fix changed no file".
    /// A defaulted field that only one call site fills in is a field that will be left empty again.
    static func applied(_ fix: FixAction, label: String, finding: DoctorFinding?, writes: [FileWrite],
                        metrics: [FixMetric], before: [FixValue?], finished: Bool = true, at now: Date = Date(),
                        startup: StartupWatch? = nil, removedSessions: [RemovedSessionSpan]? = nil,
                        prompts: PromptWatch? = nil) -> FixRecord {
        FixRecord(id: UUID().uuidString, appliedAt: now, origin: .fix, fixID: fix.id, fixLabel: label,
                  fixKind: fix.kind, findingID: finding?.id, findingTitle: finding?.title,
                  agent: finding?.agent, writes: writes, metrics: metrics, before: before, after: [],
                  checkPaths: Array(Set((finding?.paths ?? []) + writes.map(\.path))), applyFinished: finished,
                  startup: startup, removedSessions: removedSessions, prompts: prompts)
    }
}

/// The record of every fix Herdway has applied, so a backup can be traced to the change that made it.
///
/// Deliberately not inside `Backups/`: everything that enumerates that folder treats what it finds as a
/// backup, and a ledger sitting among them would be listed as one.
actor FixLedger {
    /// Newest first. A cap rather than an age rule, so the file has a bound that does not depend on the clock.
    static let capacity = 200

    /// Resolved on use, not stored, so `FS.applicationSupportOverride` — which the test bundle installs once
    /// per process — applies. Same pattern as the MCP bench store.
    private var url: URL { file ?? FS.applicationSupport.appending(path: "fix-ledger-v1.json") }
    /// nil in the app. A test that applies fixes through a model gives it a file of its own: the sandbox is one
    /// folder for the whole process, and records stamped "now" in the shared ledger are newer than every record
    /// the ledger's own tests write and read back.
    private let file: URL?

    init(file: URL? = nil) { self.file = file }

    private var cached: [FixRecord]?

    func load() -> [FixRecord] {
        if let cached { return cached }
        // Herdway's own file, read outside the scan's timeout budget: a budget spent on eight slow reads elsewhere is
        // no evidence about this file, and it was enough to set a healthy one aside and start an empty one.
        let read = GuardedIO.readData(url, budgeted: false)
        guard let data = read.data else {
            // "There is no ledger yet" and "the ledger is there and would not open" are different facts, and
            // only the first may be cached as an empty one: caching the second is followed by the next `save`
            // writing one row over a file that still holds two hundred. A read that did not answer — a
            // stalled volume, a scan that has already spent its timeout budget — takes the same remedy as an
            // undecodable file below, so the rows survive under a name that says what happened to them.
            if case .absent = read.attempt.outcome { cached = []; return [] }
            // Not attempted at all — too many earlier reads are still blocked on some other volume. The file was
            // never opened, so nothing is known about it: leave it where it is, cache nothing, and ask again on
            // the next load. Setting it aside here took every Undo row away from a healthy ledger.
            if case .skipped = read.attempt.outcome { return [] }
            guard setAside() else { return [] }
            cached = []
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let records = try? decoder.decode([FixRecord].self, from: data) {
            cached = records
            return records
        }
        // Undecodable — a shape from a later version, a hand edit, an unknown enum. Caching an empty array
        // here would be followed by the next `save` overwriting the file, so the ledger is set aside under a
        // name that says what it is instead of being destroyed.
        guard setAside() else { return [] }
        cached = []
        return []
    }

    /// Moves the current ledger out of the way, under a name that says it could not be read.
    private func setAside() -> Bool {
        // A second unreadable ledger can arrive in the same second. A timestamp alone collided with the
        // first archive, leaving this file in place for the next save to overwrite without a recovery copy.
        let aside = url.deletingLastPathComponent()
            .appending(path: "fix-ledger-v1.unreadable-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).json")
        do {
            try FileManager.default.moveItem(at: url, to: aside)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func append(_ record: FixRecord) -> [FixRecord] {
        var records = load()
        records.removeAll { $0.id == record.id }
        records.insert(record, at: 0)
        return save(records)
    }

    @discardableResult
    func update(_ record: FixRecord) -> [FixRecord] {
        var records = load()
        guard let i = records.firstIndex(where: { $0.id == record.id }) else { return append(record) }
        records[i] = record
        return save(records)
    }

    /// Refreshes the `after` values of many records at once, which is what a rescan produces.
    /// A rescan owns exactly one field: `after`. Blind-writing the whole record would let a snapshot taken
    /// before a Restore — `rebuildOutcomes` suspends for tens of milliseconds hashing files — overwrite the
    /// `undoneAt` that Restore had just set, and the row would offer to undo itself again.
    @discardableResult
    func updateAll(_ updated: [FixRecord]) -> [FixRecord] {
        var records = load()
        for record in updated {
            guard let i = records.firstIndex(where: { $0.id == record.id }) else { continue }
            records[i].after = record.after
            // A rebuild can have started before Undo saved its cutoff. Judge new follow-ups against the
            // current row, so a session that started after the restore never confirms the earlier change.
            func isInEffect(at started: Date) -> Bool {
                started > records[i].appliedAt && (records[i].undoneAt.map { started < $0 } ?? true)
            }
            if let confirmed = records[i].startup?.confirmed, !isInEffect(at: confirmed.startedAt) {
                records[i].startup?.confirmed = nil
            }
            // The first session after a change, kept once found (`StartupWatch.confirmed`), and never replaced.
            if records[i].startup != nil, records[i].startup?.confirmed == nil,
               let confirmed = record.startup?.confirmed, isInEffect(at: confirmed.startedAt) {
                records[i].startup?.confirmed = confirmed
            }
            // Keep the sessions already found, even when a concurrent pass found a different set of the
            // same size. Counts may refresh, but one late result must not replace a kept session.
            if let stored = records[i].prompts, let found = record.prompts?.after {
                var samples = stored.after.filter { isInEffect(at: $0.startedAt) }
                for sample in found where isInEffect(at: sample.startedAt) {
                    if let index = samples.firstIndex(where: { $0.sessionID == sample.sessionID }) {
                        samples[index].answered = sample.answered
                    } else if samples.count < PromptWatch.followed {
                        samples.append(sample)
                    }
                }
                samples.sort { ($0.startedAt, $0.sessionID) < ($1.startedAt, $1.sessionID) }
                records[i].prompts?.after = samples
            }
        }
        return save(records)
    }

    private func save(_ records: [FixRecord]) -> [FixRecord] {
        // A failed recovery leaves `cached` unset. Do not write over the original; the next load retries
        // its preservation after a temporary filesystem failure has been repaired.
        guard cached != nil else { return [] }
        let capped = Array(records.sorted { $0.appliedAt > $1.appliedAt }.prefix(Self.capacity))
        cached = capped
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Written directly rather than through `AtomicWriter`, which would back the ledger up into the folder
        // the ledger describes. Pruning drops rows only; a backup file is user data and is never deleted.
        if let data = try? encoder.encode(capped) { try? data.write(to: url, options: [.atomic]) }
        return capped
    }
}

/// An array element that decodes to nil instead of failing the array it is in.
struct LossyElement<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

/// One session whose transcript a change moved to the Trash: the agent and the hours it ran.
struct RemovedSessionSpan: Codable, Hashable, Sendable {
    var agent: AgentKind
    var start: Date?
    var end: Date?

    /// The sessions under `paths` — a transcript itself, or a folder holding transcripts — as spans.
    static func of(_ sessions: [SessionRecord], under paths: [String]) -> [RemovedSessionSpan] {
        guard !paths.isEmpty else { return [] }
        return sessions.filter { s in paths.contains { s.transcriptPath == $0 || s.transcriptPath.hasPrefix($0 + "/") } }
            .map { RemovedSessionSpan(agent: $0.agent, start: $0.startedAt, end: $0.endedAt) }
    }
}

/// What a card shows about a fix that has run: the number it moved, and whether it can be taken back.
struct FixOutcome: Identifiable, Hashable, Sendable {
    enum Check: Hashable, Sendable {
        case savedPending
        case complete
        case couldNotVerify(String)
        case issueRemains
        case undone

        var label: String {
            switch self {
            case .savedPending: "Change saved · check pending"
            case .complete: "Check complete"
            case .couldNotVerify: "Could not verify"
            case .issueRemains: "Check complete · issue remains"
            case .undone: "Undone"
            }
        }
    }
    struct Line: Hashable, Sendable {
        var label: String
        var before: FixValue
        var after: FixValue?
        /// Every metric Herdway tracks is one where less is better: fewer dropped descriptions, fewer tokens
        /// before the first prompt, a shorter cold start, fewer bytes, fewer orphaned processes.
        var improved: Bool? {
            guard let after else { return nil }
            if after.value == before.value { return nil }
            return after.value < before.value
        }
    }

    /// How many records the app computes an undo state for per scan. Each one hashes the files it wrote, so
    /// this is a bound on file reads per rescan, not a bound on what the ledger keeps or what can be
    /// restored: it covers every row the Backups panel prints, and a row beyond it says it was not checked
    /// and is still restorable, because `undo` re-checks.
    static let visibleLimit = 50

    var id: String
    var recordID: String
    var findingID: String?
    var findingTitle: String?
    var fixLabel: String
    var appliedAt: Date
    var lines: [Line]
    var note: String?
    var undo: UndoState
    var check: Check
    /// The first session after a change to what loads at startup, or that none has started yet (T75).
    var startup: StartupFollowUp? = nil
    /// The prompts answered in the sessions after an allow rule, or that none has started yet (T93).
    var prompts: PromptFollowUp? = nil
    var resolved: Bool { check == .complete && findingID != nil }

    var hasNumbers: Bool { lines.contains { $0.after != nil } }
}
