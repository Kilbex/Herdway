import Foundation

// MARK: - Timelines that reopen instantly (T79)
//
// A session's timeline is built by walking its whole transcript (`RequestTimeline`), and on the synthetic corpus
// (`tools/timeline_corpus.py`) that walk costs, optimized on this Mac's Apple M5 (2026-10-02): 56–114 ms at
// 0.79 MB, 281–296 ms at 3.93 MB, 1.67–1.80 s at 23.6 MB and 5.0–5.6 s at 70.7 MB. 93 % of it is the walk's record
// logic — ISO-8601 dates are about half of the samples and `String.count` on bridged tool results about a third —
// 6 % is JSONSerialization and 0.1 % is the second pass (docs/TIMELINE_PERF_RECEIPT.md). None of it changes while
// the file does not, so a timeline someone has opened is kept twice:
//
// * in memory, by `TimelineStore`, which `AppModel` owns. The pane used to keep its eight timelines in its own
//   `@State`, so leaving Sessions for any other section dropped all of them and the next visit read every
//   transcript again;
// * on disk, by `TimelineCache`, so a session opened in an earlier launch reopens from the 4.63 MB of JSON its
//   70.7 MB transcript's timeline encodes to — read and decoded in 55–58 ms — instead of a five-second walk.
//
// What may be served from either is exactly what a fresh build would return; `TimelineCacheTests` holds the
// two equal, so T65's accuracy behaviour is whatever the builder's is.

/// What a cached timeline was built from: every input `RequestTimeline.build(for:calibration:)` reads.
///
/// A lookup that differs from the stored key in any field is a miss. The transcript's size and modification time
/// are taken before the build reads it, and a build whose file moved while it read is never stored, so a key
/// always names the bytes its timeline was built from — and any write to the file changes the key.
struct TimelineCacheKey: Codable, Hashable, Sendable {
    /// `RequestTimeline.parserVersion` of the code that built it.
    var parserVersion: Int
    /// `CodeIdentity.buildFingerprint` of the build that wrote it. Checked first: see `TimelineCache.read`.
    var builtBy: String
    var path: String
    var size: Int64
    /// `contentModificationDate` in seconds since 1970, compared exactly, as `SessionIndexer.fingerprint` does.
    var modified: Double
    var recordID: String
    var agent: AgentKind
    /// Copied into the timeline (Claude), or its starting value until the rollout states one (Codex).
    var contextWindow: Int?
    /// The model Codex turns are stamped with (`record.models.first`). Claude reads its own from the transcript.
    var model: String?
    /// A digest of the tool-token calibration a Claude split was priced with. The calibration is rebuilt from every
    /// session on each index pass, and the parts are tokens at its ratios, so a timeline priced with yesterday's
    /// ratios is not the one a build would draw today. Empty for Codex, which has no split to price.
    var calibration: String
    /// A Claude child's sidecar decides which leading requests belong to its spawner. Empty for every
    /// other timeline; a digest or an explicit missing marker for a child.
    var metadata: String
}

/// Built timelines on disk, one file per transcript, under Herdway's own caches.
///
/// Written with `Data.write(options: .atomic)`, not `AtomicWriter`: this is Herdway's own derived data, not a file of
/// the person's, and `AtomicWriter` backs every write up into the Backups folder a person restores from.
struct TimelineCache: Sendable {
    /// The folder under `FS.cachesDirectory`. Its entries are refused rather than renamed when the code changes.
    static let folderName = "timelines"
    static let entryExtension = "timeline"
    /// A file that would not decode, moved out of the way and still counted against the bounds below.
    static let setAsideExtension = "unreadable"

    /// Sixty-four timelines or 32 MB, whichever binds first, least recently used out first. Measured entries run
    /// from 0.05 MB (the 0.79 MB synthetic transcript, 101 points) to 4.63 MB (70.7 MB, 9,090 points), about 510
    /// bytes a point with its parts; at that rate this Mac's largest real session, 1,948 requests in a 79 MB
    /// transcript, would be ≈ 1 MB (an estimate: its parts were not measured for this). 32 MB is about five times
    /// the session cache's own ≈ 6.7 MB.
    static let standardMaxEntries = 64
    static let standardMaxBytes: Int64 = 32_000_000
    /// A key contains paths and small metadata, never transcript text. Bound corrupt headers separately.
    static let maxHeaderBytes = 65_536

    /// nil in the app: `FS.cachesDirectory` is resolved on every use, so `FS.applicationSupportOverride` — which
    /// the test bundle installs after the model may already exist — applies. A test hands its own folder.
    var directory: URL? = nil
    var maxEntries = TimelineCache.standardMaxEntries
    var maxBytes = TimelineCache.standardMaxBytes
    /// What a hit stamps on its entry as the time it was last used. A parameter so a fixture can order entries
    /// without sleeping between writes.
    var clock: @Sendable () -> Date = { Date() }

    var folder: URL { directory ?? FS.cachesDirectory.appending(path: Self.folderName) }

    /// What a lookup found. Every miss is named, so the stamp and a fixture can say which rule refused an entry.
    enum Lookup: Sendable, Equatable {
        case hit(SessionTimeline)
        case absent
        /// Written by a different build of Herdway. Checked before anything else, as the session cache does.
        case otherBuild
        case otherParser
        /// The transcript, the record or the calibration is not what the entry was built from.
        case changed
        /// The file would not decode. It has been set aside, never adopted.
        case unreadable

        var isHit: Bool { if case .hit = self { true } else { false } }
    }

    // MARK: Keys

    /// A file's size and modification time, read in one call so the two cannot straddle a write.
    struct Stamp: Hashable, Sendable {
        var size: Int64
        var modified: Double
    }

    /// nil when there is no file: deleted by the agent's retention, or never a path at all.
    ///
    /// Read fresh, for the reason `FS.modificationDate` gives: a `URL` remembers the values it read before.
    static func stamp(of url: URL) -> Stamp? {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        guard let values = try? fresh.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let modified = values.contentModificationDate else { return nil }
        return Stamp(size: Int64(values.fileSize ?? 0), modified: modified.timeIntervalSince1970)
    }

    /// Whether a record's timeline can be kept at all: only the two agents with a builder, and only from a file.
    /// OpenCode and Copilot keep sessions in a database (`db:`), and the rest draw nothing a cache could save.
    static func keeps(_ record: SessionRecord) -> Bool {
        (record.agent == .claude || record.agent == .codex || (record.agent == .antigravity && record.transcriptPath.hasSuffix(".db"))) && !record.transcriptPath.hasPrefix("db:")
    }

    /// The key `record`'s timeline is stored under right now, or nil when there is nothing to key.
    static func key(for record: SessionRecord, calibration: ToolTokenCalibration) -> TimelineCacheKey? {
        guard keeps(record), let stamp = stamp(of: URL(fileURLWithPath: record.transcriptPath)) else { return nil }
        var digest = ""
        if record.agent == .claude {
            // No digest, no key: a calibration that would not encode cannot be told from another one.
            guard let d = calibrationDigest(calibration) else { return nil }
            digest = d
        }
        guard let metadata = metadataDigest(for: record) else { return nil }
        return TimelineCacheKey(parserVersion: RequestTimeline.parserVersion, builtBy: CodeIdentity.buildFingerprint,
                                path: record.transcriptPath, size: stamp.size, modified: stamp.modified,
                                recordID: record.id, agent: record.agent, contextWindow: record.contextWindow,
                                model: record.agent == .codex ? record.models.first : nil, calibration: digest, metadata: metadata)
    }

    /// An unreadable sidecar cannot supply a stable key. A missing one can: its later arrival is a change.
    static func metadataDigest(for record: SessionRecord) -> String? {
        if record.agent == .antigravity {
            return stamp(of: URL(fileURLWithPath: record.transcriptPath + "-wal")).map { "\($0.size):\($0.modified)" } ?? "no-wal"
        }
        guard record.agent == .claude, record.isChild else { return "" }
        let sidecar = URL(fileURLWithPath: record.transcriptPath).deletingPathExtension().appendingPathExtension("meta.json")
        guard FS.exists(sidecar) else { return "missing" }
        guard let data = FS.readData(sidecar) else { return nil }
        return FS.sha256(data)
    }

    /// SHA-256 of the calibration's sorted-key JSON. `Hasher` is seeded per process and a digest is stored on disk,
    /// the reason `SessionIndexer.stableHash` exists.
    static func calibrationDigest(_ calibration: ToolTokenCalibration) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(calibration) else { return nil }
        return FS.sha256(data)
    }

    /// The key to store a fresh build under, or nil when it must not be stored.
    ///
    /// `before` is the key taken before the build read the file and `after` the file's stamp once it finished. A
    /// transcript an agent is still writing grows during the read, and a timeline of the bytes read up to some
    /// instant stored under the stamp taken afterwards would be served as the whole file for as long as the file
    /// then sat still — so a build whose file moved at all is drawn and not kept. Nor is one whose read stopped
    /// early (`readStoppedEarly`): a retry may read further with the file unchanged. A child's sidecar must
    /// also still have the digest taken before the walk; it can change independently of the transcript.
    static func keyToStore(_ timeline: SessionTimeline, before: TimelineCacheKey?, after: Stamp?, metadataAfter: String? = "") -> TimelineCacheKey? {
        guard let before, let after, after == Stamp(size: before.size, modified: before.modified),
              before.metadata == metadataAfter,
              !timeline.readStoppedEarly, timeline.recordID == before.recordID, timeline.agent == before.agent else { return nil }
        return before
    }

    /// One file per transcript, so a newer build of a growing transcript replaces the older one instead of
    /// queueing behind it for eviction. The key inside the file says which version it is.
    static func fileName(for key: TimelineCacheKey) -> String {
        String(FS.sha256(Data("\(key.agent.rawValue)|\(key.path)".utf8)).prefix(40)) + "." + entryExtension
    }

    // MARK: Reading

    /// The timeline stored for `key`, or why there is none.
    ///
    /// An entry is the key's JSON, a newline, then the timeline's JSON. JSONEncoder never writes a raw newline,
    /// so the first one ends the key. Read a bounded header first; a stale entry never loads the body.
    /// A matching entry reads at most the cache's byte budget before decoding.
    func read(_ key: TimelineCacheKey) -> Lookup {
        let url = folder.appending(path: Self.fileName(for: key))
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            guard FS.exists(url) else { return .absent }
            setAside(url)
            return .unreadable
        }
        defer { try? handle.close() }
        // Read the header from the same descriptor as the body. A cache replacement cannot pair a new
        // header with old contents, and a stale entry no longer allocates its entire timeline just to refuse it.
        guard let bytes = try? handle.seekToEnd(), bytes > 0, maxBytes > 0, bytes <= UInt64(maxBytes),
              (try? handle.seek(toOffset: 0)) != nil else {
            setAside(url)
            return .unreadable
        }
        var header = Data()
        var split: Data.Index?
        do {
            while header.count < Self.maxHeaderBytes && split == nil {
                let chunk = try handle.read(upToCount: min(4_096, Self.maxHeaderBytes - header.count)) ?? Data()
                if chunk.isEmpty { break }
                let start = header.count
                header.append(chunk)
                split = header[start...].firstIndex(of: 0x0A)
            }
        } catch {
            setAside(url)
            return .unreadable
        }
        guard let split,
              let stored = try? JSONDecoder().decode(TimelineCacheKey.self, from: header[..<split]) else {
            setAside(url)
            return .unreadable
        }
        // The build first, as `SessionIndexer.classifyCache` orders it: a different build is the reason a person can
        // act on, and a parser version that moved under the same build could only be a hand-edited file.
        guard stored.builtBy == key.builtBy else { return .otherBuild }
        guard stored.parserVersion == key.parserVersion else { return .otherParser }
        guard stored == key else { return .changed }
        let bodyOffset = UInt64(split + 1)
        guard bytes >= bodyOffset, bytes - bodyOffset < UInt64(Int.max),
              (try? handle.seek(toOffset: bodyOffset)) != nil,
              let body = try? handle.read(upToCount: Int(bytes - bodyOffset) + 1),
              body.count == Int(bytes - bodyOffset),
              let timeline = try? JSONDecoder().decode(SessionTimeline.self, from: body),
              timeline.recordID == key.recordID, timeline.agent == key.agent else {
            setAside(url)
            return .unreadable
        }
        // Use renews the entry, and the file system's own clock is the recency order eviction reads — so no index
        // file can disagree with the entries it describes.
        try? FileManager.default.setAttributes([.modificationDate: clock()], ofItemAtPath: url.path)
        return .hit(timeline)
    }

    /// Moves an undecodable entry out of the way under a name that says so, as `QuotaHistory` does. Never adopted
    /// and never decoded again; it counts against the bounds like any entry and leaves with the oldest.
    private func setAside(_ url: URL) {
        let aside = url.deletingPathExtension().appendingPathExtension(Self.setAsideExtension)
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: url, to: aside)
    }

    // MARK: Writing

    /// Writes and evictions in this process take turns, so two builds finishing together cannot both count the
    /// folder as it was before either of them wrote.
    private static let writeLock = NSLock()

    /// The bytes an entry holds. Nil when the timeline would not encode.
    static func encode(_ timeline: SessionTimeline, key: TimelineCacheKey) -> Data? {
        let encoder = JSONEncoder()
        guard var data = try? encoder.encode(key), data.count < Self.maxHeaderBytes,
              let body = try? encoder.encode(timeline) else { return nil }
        data.append(0x0A)
        data.append(body)
        return data
    }

    /// Stores `timeline` under `key`, then evicts down to the bounds. False when nothing was written — an entry
    /// larger than the whole byte bound is not kept at all rather than emptying the folder for itself.
    @discardableResult
    func write(_ timeline: SessionTimeline, key: TimelineCacheKey) -> Bool {
        guard timeline.recordID == key.recordID, timeline.agent == key.agent,
              let data = Self.encode(timeline, key: key), Int64(data.count) <= maxBytes else { return false }
        Self.writeLock.lock()
        defer { Self.writeLock.unlock() }
        let name = Self.fileName(for: key)
        let url = folder.appending(path: name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic])
        } catch {
            return false
        }
        try? FileManager.default.setAttributes([.modificationDate: clock()], ofItemAtPath: url.path)
        evict(keeping: name)
        return true
    }

    /// What the folder holds, least recently used first.
    func entries() -> [(url: URL, used: Date, bytes: Int64)] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let listed = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                     options: [.skipsHiddenFiles])) ?? []
        return listed.compactMap { url -> (url: URL, used: Date, bytes: Int64)? in
            guard url.pathExtension == Self.entryExtension || url.pathExtension == Self.setAsideExtension,
                  let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
            return (url, values.contentModificationDate ?? .distantPast, Int64(values.fileSize ?? 0))
        }
        .sorted { $0.used != $1.used ? $0.used < $1.used : $0.url.lastPathComponent < $1.url.lastPathComponent }
    }

    /// Removes the least recently used entries until both bounds hold. `keeping` is the entry just written.
    func evict(keeping name: String? = nil) {
        let all = entries()
        var count = all.count
        var bytes = all.reduce(Int64(0)) { $0 + $1.bytes }
        for entry in all where count > maxEntries || bytes > maxBytes {
            guard entry.url.lastPathComponent != name else { continue }
            try? FileManager.default.removeItem(at: entry.url)
            count -= 1
            bytes -= entry.bytes
        }
    }
}

// MARK: - The model's store

/// The timelines the Sessions pane has drawn, held by `AppModel` so they outlive the pane.
///
/// Main-actor state that publishes nothing: an insert happens on every selection, and a `@Published` value
/// changing that often would re-render every view holding the model. The pane that asked redraws itself when its
/// `load` returns.
@MainActor
final class TimelineStore {
    /// Eight, as the pane always held: a reader moves between a handful of sessions, and a ninth is one already
    /// passed twice. The disk has the rest.
    nonisolated static let standardMemoryLimit = 8
    /// The second memory bound, in points plus parts across every timeline held. The memory used to go with the
    /// pane; now it stays for the life of the app, so it gets a bound that does not depend on how long the eight
    /// sessions were. The 70.7 MB synthetic transcript's timeline weighs 44,280 (4.63 MB as JSON), so eight of them
    /// would hold 354,240; this keeps four and a half of those, and eight of this Mac's longest real session
    /// (1,948 requests) at the synthetic corpus's 3.9 parts a request. The newest entry is never evicted for it.
    nonisolated static let standardMemoryWeight = 200_000

    /// Where a timeline came from, for the stamp and for fixtures.
    enum Source: String, Sendable {
        /// Already in memory under this key.
        case memory
        /// In memory under an older key, and nothing it was built from has changed. Every scan re-stamps the
        /// index and so re-keys the pane; this is the common case on ⌘R and while the watcher runs.
        case unchanged
        case disk
        case built
    }

    struct Resolution: Sendable {
        var timeline: SessionTimeline
        var source: Source
        /// What it was built from, when it may be kept; nil for a build that must not be stored on disk.
        var key: TimelineCacheKey?
        /// Why the disk had nothing for a build, when there was a key to look up.
        var miss: TimelineCache.Lookup?
    }

    let disk: TimelineCache
    let memoryLimit: Int
    let memoryWeight: Int

    private(set) var built: [String: SessionTimeline] = [:]
    /// Least recently used first.
    private(set) var order: [String] = []
    private var sources: [String: TimelineCacheKey] = [:]
    private var weights: [String: Int] = [:]
    /// The load running for each session, by record id, and the pane key it was started for. Leaving Sessions and
    /// coming back while a 70 MB transcript is being read waits for that walk instead of starting a second one, and
    /// so does a rescan that re-keys the pane meanwhile: it used to start another 5.6 s walk of the same file on
    /// every re-stamp of the index, and the walks ran side by side because none of them can be stopped.
    private var inFlight: [String: (key: String, task: Task<Resolution, Error>, demand: TimelineReadDemand)] = [:]
    private let readExecutor: PresentationExecutor
    var pendingReadCount: Int { inFlight.count }
    /// Disk writes not yet finished, so a fixture can wait for them. Each removes itself when it is done.
    private var writes: [UUID: Task<Void, Never>] = [:]
    /// Writes that finished before they were registered.
    private var finishedWrites: Set<UUID> = []

    init(disk: TimelineCache = TimelineCache(), memoryLimit: Int = TimelineStore.standardMemoryLimit,
         memoryWeight: Int = TimelineStore.standardMemoryWeight, readExecutor: PresentationExecutor = PresentationExecutor()) {
        self.disk = disk
        self.memoryLimit = max(1, memoryLimit)
        self.memoryWeight = memoryWeight
        self.readExecutor = readExecutor
    }

    /// Points plus parts: what a timeline holds, near enough in proportion to its bytes.
    nonisolated static func weight(_ timeline: SessionTimeline) -> Int {
        timeline.points.reduce(timeline.points.count) { $0 + $1.parts.count }
    }

    var heldWeight: Int { weights.values.reduce(0, +) }

    // MARK: Drawing

    /// The timeline to draw for `key`: the one built for it, or — while that one is being built — the newest one
    /// built for the same record.
    ///
    /// Every scan re-stamps the index, so every scan changes the key, including one that found this transcript
    /// unchanged. Drawing only an exact match swapped the chart for "Building timeline…" on each rescan — ⌘R, an
    /// applied fix, the watcher while an agent runs — and took the pinned bar and the inputs table's scroll
    /// position with it.
    nonisolated static func drawn(_ built: [String: SessionTimeline], order: [String], key: String, recordID: String) -> SessionTimeline? {
        if let current = built[key] { return current }
        let sameRecord = recordID + "|"
        return order.last { $0.hasPrefix(sameRecord) }.flatMap { built[$0] }
    }

    func drawn(key: String, recordID: String) -> SessionTimeline? {
        Self.drawn(built, order: order, key: key, recordID: recordID)
    }

    // MARK: Loading

    /// The timeline for `record` under the pane's `key`: from memory, from an unchanged older entry, from the disk,
    /// or built — in that order.
    ///
    /// One background read at a time across selections. Queued reads without a remaining caller are skipped;
    /// a read already in progress finishes into the bounded cache. Multiple panes still share one read.
    @discardableResult
    func load(_ record: SessionRecord, key: String, calibration: ToolTokenCalibration) async throws -> Resolution {
        while true {
            try Task.checkCancellation()
            if let timeline = built[key], sources[key] != nil {
                touch(key)
                return Resolution(timeline: timeline, source: .memory, key: sources[key])
            }
            guard let running = inFlight[record.id] else { break }
            do {
                let resolution = try await waitForRead(running.task, demand: running.demand, reader: running.demand.retain())
                if running.key == key { return resolution }
            } catch {
                // A previous caller cancelled just before this caller joined. Retry if this pane still wants it.
                try Task.checkCancellation()
            }
        }
        let previous = latest(for: record.id), disk = self.disk, executor = readExecutor
        let writeID = UUID(), demand = TimelineReadDemand()
        let reader = demand.retain()
        let work = Task.detached(priority: .userInitiated) { [weak self] () throws -> (Resolution, Task<Void, Never>?) in
            try await executor.run { [weak self] in
                try demand.check()
                let resolution = TimelineStore.resolve(record, calibration: calibration, previous: previous, disk: disk)
                guard resolution.source == .built, let cacheKey = resolution.key else { return (resolution, nil) }
                return (resolution, TimelineStore.keep(resolution.timeline, as: cacheKey, on: disk, id: writeID, for: self))
            }
        }
        let task = Task { @MainActor [weak self] () throws -> Resolution in
            defer { self?.inFlight[record.id] = nil }
            let (resolution, write) = try await work.value
            if let write { self?.register(write, id: writeID) }
            self?.store(resolution, for: key, recordID: record.id)
            return resolution
        }
        inFlight[record.id] = (key, task, demand)
        return try await waitForRead(task, demand: demand, reader: reader)
    }

    private func waitForRead(_ task: Task<Resolution, Error>, demand: TimelineReadDemand, reader: UUID) async throws -> Resolution {
        defer { demand.release(reader) }
        let resolution = try await withTaskCancellationHandler { try await task.value } onCancel: { demand.release(reader) }
        try Task.checkCancellation()
        return resolution
    }

    /// Kept on disk beside the drawing rather than before it, so a first open waits for none of it: the encode is
    /// 67 ms and the write 4 ms for the largest synthetic transcript.
    ///
    /// At the build's own priority, not `.utility`. Measured with `tools/timeline_probe.sh` on 2026-10-02 while other
    /// builds kept this Mac at a load average of 11–15: at utility priority the 1.54 MB entry of the 23.6 MB
    /// transcript was still unwritten when the probe quit the app, a quarter of a second at most after the stamp,
    /// in each of the first 7 launches — so each of them read the transcript again. A write that does not finish
    /// costs nothing but that: `Data.write(options: .atomic)` leaves the old entry or none, never half of one.
    private nonisolated static func keep(_ timeline: SessionTimeline, as cacheKey: TimelineCacheKey, on disk: TimelineCache,
                                         id: UUID, for store: TimelineStore?) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) { [weak store] in
            _ = disk.write(timeline, key: cacheKey)
            await store?.finishWrite(id)
        }
    }

    /// A write is registered from the main actor after it has started, so a small one can finish first; the two
    /// sets meet in the middle and neither keeps a finished write.
    private func register(_ write: Task<Void, Never>, id: UUID) {
        if finishedWrites.remove(id) == nil { writes[id] = write }
    }

    private func finishWrite(_ id: UUID) {
        if writes.removeValue(forKey: id) == nil { finishedWrites.insert(id) }
    }

    /// The off-main half of `load`: one stat, then the disk, then the walk.
    nonisolated static func resolve(_ record: SessionRecord, calibration: ToolTokenCalibration,
                                    previous: (key: TimelineCacheKey, timeline: SessionTimeline)?,
                                    disk: TimelineCache) -> Resolution {
        let before = TimelineCache.key(for: record, calibration: calibration)
        if let before, let previous, previous.key == before {
            return Resolution(timeline: previous.timeline, source: .unchanged, key: before)
        }
        var miss: TimelineCache.Lookup?
        if let before {
            let lookup = disk.read(before)
            if case .hit(let timeline) = lookup { return Resolution(timeline: timeline, source: .disk, key: before) }
            miss = lookup
        }
        let timeline = RequestTimeline.build(for: record, calibration: calibration)
        let after = TimelineCache.keeps(record) ? TimelineCache.stamp(of: URL(fileURLWithPath: record.transcriptPath)) : nil
        return Resolution(timeline: timeline, source: .built,
                          key: TimelineCache.keyToStore(timeline, before: before, after: after,
                                                        metadataAfter: TimelineCache.metadataDigest(for: record)), miss: miss)
    }

    /// Waits for every disk write started so far.
    func settle() async {
        for write in Array(writes.values) { await write.value }
    }

    // MARK: Memory

    /// The newest entry for `recordID` and what it was built from, when that is known.
    private func latest(for recordID: String) -> (key: TimelineCacheKey, timeline: SessionTimeline)? {
        let sameRecord = recordID + "|"
        guard let id = order.last(where: { $0.hasPrefix(sameRecord) }), let key = sources[id], let timeline = built[id] else { return nil }
        return (key, timeline)
    }

    func store(_ resolution: Resolution, for id: String, recordID: String) {
        // The build this one replaces was kept only to draw while this one ran (`drawn`); left in, every rescan of
        // the session on screen pushed another session's timeline out of the eight.
        let sameRecord = recordID + "|"
        for stale in order where stale != id && stale.hasPrefix(sameRecord) { forget(stale) }
        order.removeAll { $0 != id && $0.hasPrefix(sameRecord) }
        built[id] = resolution.timeline
        sources[id] = resolution.key
        weights[id] = Self.weight(resolution.timeline)
        touch(id)
        while order.count > memoryLimit || (order.count > 1 && heldWeight > memoryWeight), let oldest = order.first {
            forget(oldest)
            order.removeFirst()
        }
    }

    func touch(_ id: String) {
        order.removeAll { $0 == id }
        order.append(id)
    }

    private func forget(_ id: String) {
        built[id] = nil
        sources[id] = nil
        weights[id] = nil
    }
}
