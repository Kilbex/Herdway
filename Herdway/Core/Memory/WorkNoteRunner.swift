import CryptoKit
import Foundation
import MemoPierKit
import MemoPierWire

struct WorkNoteTarget: Sendable {
    var id: String
    var root: String
    var clearedAt: Double
    var notes: MemoryJSON
    var allowsCrossFiling = true
}
struct WorkNoteSubmission: Sendable {
    let session: SessionRecord
    let requestedAt: ContinuousClock.Instant
    let labels: MemoryLabelsStore
}
protocol WorkNoteClient: Sendable {
    func workNotesEnabled() async throws -> Bool
    func workNoteTargets(paths: [String]) async throws -> [String: WorkNoteTarget]
    func putWorkNote(root: String, note: MemoryJSON, submission: WorkNoteSubmission) async throws -> MemoryJSON?
}
extension ProjectMemoryClient: WorkNoteClient {
    func workNotesEnabled() throws -> Bool { try manager().workNotesEnabled() }
    func workNoteTargets(paths: [String]) throws -> [String: WorkNoteTarget] {
        let manager = manager()
        guard try manager.workNotesEnabled() else { return [:] }
        let access = memoryFolderAccess()
        let bindings = Dictionary(uniqueKeysWithValues: Set(paths).compactMap { path in
            guard access.canRead(path) else { return nil as (String, WorkNoteRoot)? }
            let canonical = Wire.canonical(path)
            guard access.canRead(canonical),
                  let binding = try? WorkNoteRoot.resolve(canonical, home: manager.locations.home, canRead: access.canRead),
                  access.canRead(binding.path) else { return nil }
            return (path, binding)
        })
        let snapshots = try? manager.workNoteRootStatuses(Array(bindings.values))
        var result: [String: WorkNoteTarget] = [:]
        // Roots are canonical, so compare with the agents' folders as written and resolved,
        // including a configured CLAUDE_CONFIG_DIR or CODEX_HOME.
        let environment = manager.locations.agentEnvironment ?? [:]
        let agentFolders = ([manager.locations.user(".claude").path, manager.locations.user(".codex").path, manager.locations.user(".gemini").path]
            + ["CLAUDE_CONFIG_DIR", "CODEX_HOME"].compactMap { environment[$0] }.filter { $0.hasPrefix("/") })
            .flatMap { [$0, Wire.canonical($0)] }
        for (path, binding) in bindings {
            // Keep healthy roots writable if just one stored note failed to decode.
            var status = snapshots?[binding.key]
            if snapshots == nil {
                status = try? manager.workNoteRootStatus(binding.path)
                if status == nil, (try? manager.workNotesExcluded(root: binding.path)) == false {
                    status = .object(["on": .bool(true), "notes": .array([])])
                }
            }
            guard let value = status, value["on"] == .bool(true) else { continue }
            // The folder itself counts too: an agent folder inside a repository (a symlinked
            // dotfiles checkout) resolves to that repository, an ancestor of the agent folder.
            let folder = Wire.canonical(path)
            let agentFolder = agentFolders.contains { Wire.under(binding.path, $0) || Wire.under(folder, $0) }
            result[path] = WorkNoteTarget(id: binding.key, root: binding.path, clearedAt: value["cleared_at"]?.number ?? 0, notes: value["notes"] ?? .array([]), allowsCrossFiling: !agentFolder)
        }
        return result
    }
    func putWorkNote(root: String, note: MemoryJSON, submission: WorkNoteSubmission) async throws -> MemoryJSON? {
        let locations = manager().locations
        let written = try await submission.labels.submitWorkNote(submission.session, requestedAt: submission.requestedAt) {
            try ProjectManager(locations: locations).putWorkNote(root: root, note: note)
        }
        if written != nil { invalidateDerivedCaches() }
        return written
    }
    func workNoteProjects() throws -> [ManagedProject] {
        guard FileManager.default.fileExists(atPath: manager().directory.appending(path: "projects.json").path) else { return [] }
        return try manager().registeredProjects().filter { $0.enabled && $0.workNotes == true }
    }
    func workNotes(project: String) throws -> MemoryJSON { try manager().listWorkNotes(project) }
    func setWorkNotes(path: String, enabled: Bool) throws { try setGlobalWorkNotes(enabled) }
    func clearWorkNotes(path: String) throws {
        defer { invalidateDerivedCaches() }
        try manager().clearWorkNotes(root: path)
    }
    func workNotePreview(path: String, actor: String) throws -> (text: String, startup: String?) {
        let manager = manager()
        let connection = MemoryConnection(locations: manager.locations, path: path, actor: actor, project: MemoryConnection.automatic, profile: .agent)
        return (try manager.showWorkNote(root: path, actor: actor), try connection.startupText()?.components(separatedBy: "\n\n").first.flatMap { $0.contains(AgentSurface.pickupMarker) ? $0 : nil })
    }
}

struct WorkNoteRunInput: Sendable {
    var records: [SessionRecord]
    var roots: [String: String]
    var git: GitSnapshot
    var live: [LiveSession] = []
    var refreshing: Set<String> = []
    var checkGitForEdits = false
}

/// One serialized owner-side writer. Timers carry session ids, never composed notes.
/// Failures wait for another trigger; only quiet-period timers schedule themselves.
actor WorkNoteRunner {
    static let shared = WorkNoteRunner()
    enum Trigger: Sendable { case launch, rescan, turnEnd, quiet }
    struct Result: Sendable { var at: Date?; var agent: String?; var error: String?; var root: String? = nil; var failures = 0 }
    typealias Gather = @Sendable (SessionRecord, [SessionRecord], GitSnapshot, String?, Date) async -> HandoffInputs?
    typealias ReadGit = @Sendable ([ChangedFile], GitSnapshot) async -> GitSnapshot
    private let quietSeconds: Double
    private let minimumInterval: Double
    private let startedAt: Date
    private let labelsStore: MemoryLabelsStore
    private var writtenModification: [String: [String: Date]] = [:]
    private var writtenWorkingDigest: [String: [String: Data]] = [:]
    private var leaseActive = true
    private struct Attempt {
        var at: Date
        var record: Date
        var state: String
        var files: [String: String]
        var commands: SessionRecord.CommandExecutions?
    }
    private var attempts: [String: Attempt] = [:]
    private var results: [String: Result] = [:]
    private var sessionNotes: [String: String] = [:]
    private var timers: [String: (requestedAt: ContinuousClock.Instant, task: Task<Void, Never>)] = [:]
    private var previous: [String: LiveState] = [:]
    private var latest: WorkNoteRunInput?
    private var hasNotes = false
    private var running = false
    /// Coalescing a targeted request into a full pass must neither revive another
    /// session's revoked request nor discard a fresh request after opt-in.
    private struct Requests {
        var all: ContinuousClock.Instant?
        var bySession: [String: ContinuousClock.Instant] = [:]
        subscript(_ id: String) -> ContinuousClock.Instant? { bySession[id] ?? all }
        mutating func include(_ sessions: Set<String>?, at time: ContinuousClock.Instant) {
            if let sessions {
                for id in sessions { bySession[id] = max(self[id] ?? time, time) }
            } else {
                all = max(all ?? time, time)
                bySession = bySession.filter { $0.value > time }
            }
        }
    }
    private var pending: (client: any WorkNoteClient, onChange: (@Sendable () async -> Void)?, requests: Requests)?
    private var gitToolResolution: Task<String?, Never>?
    private let readGit: ReadGit?
    init(quietSeconds: Double = 20, minimumInterval: Double = 60, startedAt: Date = Snapshotter.launchedAt,
         labelsStore: MemoryLabelsStore = .shared, readGit: ReadGit? = nil) {
        self.quietSeconds = quietSeconds
        self.minimumInterval = minimumInterval
        self.startedAt = startedAt
        self.labelsStore = labelsStore
        self.readGit = readGit
    }

    /// Read only the files this note is about, when the note is actually due. The result belongs to
    /// this composition, never the global Git snapshot whose other files may have different read times.
    private func gitForNote(_ record: SessionRecord, members: [SessionRecord], previous: GitSnapshot) async -> GitSnapshot {
        guard latest?.checkGitForEdits == true else { return GitSnapshot(unavailable: .switchedOff) }
        guard let files = EditRollup.files(of: record, members: members),
              files.contains(where: { $0.tally.wasChanged && $0.tally.place.isCheckedWithGit }) else { return previous }
        let answer: GitSnapshot
        if let readGit {
            answer = await readGit(files, previous)
        } else {
            // At most one tool lookup per writer, including when a lookup exceeds the note's deadline.
            let resolution = gitToolResolution ?? Task { await GitTool.resolve() }
            gitToolResolution = resolution
            answer = await WorkNoteGit.read(files: files, previous: previous, resolve: { await resolution.value })
        }
        return latest?.checkGitForEdits == true ? answer : GitSnapshot(unavailable: .switchedOff)
    }
    func result(project: String) -> Result? { results[project] }
    func noteID(session: String) -> String? { sessionNotes[session] }
    var isBusy: Bool { running || pending != nil || !timers.isEmpty }
    func gitSettingChanged(enabled: Bool) { latest?.checkGitForEdits = enabled }
    func setLeaseActive(_ active: Bool) { leaseActive = active }

    private static let volatileWorkingKeys: Set<String> = [
        "observed", "git_read_at", "catch_up", "last_record", "writer_redactions"
    ]
    private static func workingContentDigest(_ payload: MemoryJSON) -> Data? {
        guard var object = payload.object else { return nil }
        for key in volatileWorkingKeys { object.removeValue(forKey: key) }
        guard let encoded = try? Wire.encode(MemoryJSON.object(object)) else { return nil }
        return Data(SHA256.hash(data: encoded))
    }

    /// A user's continuation may bypass the quiet period, but never policy, clear watermarks or a live turn.
    func ensureNote(_ record: SessionRecord, input: WorkNoteRunInput, client: any WorkNoteClient,
                    labels: MemoryLabels = MemoryLabels(),
                    waitForWriter: @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(50)) }) async -> (id: String, root: String)? {
        let requestedAt = ContinuousClock.now
        guard Self.eligible(record, labels: labels), SessionContinue.finished(record, input: input) else { return nil }
        latest = input
        // An in-flight writer must finish before its result can be used. No second writer is created.
        for _ in 0..<600 {
            guard await labelsStore.exclusionUnchanged(record.id, since: requestedAt) else { return nil }
            if !running { break }
            do { try await waitForWriter() } catch { return nil }
        }
        guard !running, !Task.isCancelled, let current = latest,
              SessionContinue.finished(record, input: current) else { return nil }
        if leaseActive {
            await run(current, client: client, trigger: .quiet, labels: labels, onlySessions: [record.id], immediate: true,
                      requestedAt: requestedAt)
        }
        guard (try? await client.workNotesEnabled()) == true,
              let targets = try? await client.workNoteTargets(paths: [record.projectPath]),
              let target = targets[record.projectPath],
              let currentLabels = try? await labelsStore.workNoteLabels(requestedAt: requestedAt),
              !Task.isCancelled, Self.eligible(record, labels: currentLabels), let latest,
              SessionContinue.finished(record, input: latest) else { return nil }
        let id = WorkNote.identifier(agent: record.agent.memoryActor, session: record.sessionId)
        guard (target.notes.array ?? []).contains(where: {
            $0["id"]?.string == id && $0["state"]?.string == "ended" &&
                ($0["last_record"]?.number ?? 0) >= (record.endedAt?.timeIntervalSince1970 ?? .infinity)
        }) else { return nil }
        sessionNotes[record.id] = id
        return (id, target.id)
    }
    struct FailedRoot: Sendable, Equatable {
        var path: String
        var failures: Int
        var error: String?
    }
    func failedRoots() -> [String] { results.values.filter { $0.failures >= 3 }.compactMap(\.root) }
    func failedRootDetails() -> [FailedRoot] {
        results.values
            .filter { $0.failures >= 3 }
            .compactMap { r in r.root.map { FailedRoot(path: $0, failures: r.failures, error: r.error) } }
            .sorted { $0.path < $1.path }
    }
    func settingsChanged(client: any WorkNoteClient) async {
        hasNotes = (try? await client.workNotesEnabled()) == true
        guard leaseActive else { return }
        if hasNotes, let latest { await run(latest, client: client, trigger: .rescan) }
    }
    static func due(now: Date, record: Date, lastAttempt: Date?, storedRecord: Double?, quietSeconds: Double = 20) -> Bool {
        now.timeIntervalSince(record) >= quietSeconds && now.timeIntervalSince(record) <= 72 * 3600
            && (lastAttempt.map { now.timeIntervalSince($0) >= 60 } ?? true)
            && record.timeIntervalSince1970 > (storedRecord ?? 0)
    }
    static func eligible(_ record: SessionRecord, labels: MemoryLabels) -> Bool {
        // A Codex rollout past 60 MB is read from its tail, and that walk reads only token counters: no prompt, turn or
        // ending. Such a session dropped out here, and its note stayed at "working" for 14 days (codex 01a24f48, 61.5 MB,
        // 2026-12-07). The tokens its counter says it spent are the evidence of work instead: 1,103 of this Mac's 1,141
        // tail-read Codex threads carry them, and none carries a prompt (2026-12-13).
        let prompted = record.userMessages > 0 || (!record.transcriptFullyParsed && record.usage.total > 0)
        guard MemoryPickups.ordinary(record, labels: labels), prompted,
              record.endedAt != nil, record.transcriptPath.hasPrefix("/") else { return false }
        if record.agent == .antigravity && record.transcriptPath.hasSuffix(".db") {
            return FS.exists(URL(fileURLWithPath: record.transcriptPath))
        }
        return HandoffGatherer.transcript(record.transcriptPath) != nil
    }
    private static func states(_ sessions: [LiveSession]) -> [String: LiveState] {
        var states: [String: LiveState] = [:]
        for session in sessions {
            let key = "\(session.agent.rawValue)|\(session.sessionId)"
            // An idle duplicate cannot settle either a working turn or a permission wait.
            if let state = states[key] {
                switch (state, session.state) {
                case (.working, _), (.waiting, .ready), (.waiting, .running): continue
                default: break
                }
            }
            states[key] = session.state
        }
        return states
    }
    private func sourceIsCurrent(_ record: SessionRecord, state: LiveState?) -> Bool {
        guard let latest, !latest.refreshing.contains(record.id), let current = latest.records.first(where: { $0.id == record.id }),
              current.projectPath == record.projectPath, current.transcriptPath == record.transcriptPath,
              current.lastPromptAt == record.lastPromptAt, current.endedAt == record.endedAt,
              current.lastTurnEnding == record.lastTurnEnding else { return false }
        return Self.states(latest.live)[record.id] == state
    }
    func observe(_ input: WorkNoteRunInput, client: any WorkNoteClient = ProjectMemoryClient(), onChange: (@Sendable () async -> Void)? = nil) async {
        latest = input
        let current = Self.states(input.live)
        let prior = previous
        previous = current
        guard hasNotes, leaseActive else { return }
        let ended = prior.contains { key, old in
            switch (old, current[key]) {
            case (.working, .waiting), (.working, .ready), (.working, nil),
                 (.waiting, .ready), (.waiting, nil): true
            default: false
            }
        }
        if ended { await run(input, client: client, trigger: .turnEnd, onChange: onChange) }
    }
    func run(_ input: WorkNoteRunInput, client: any WorkNoteClient = ProjectMemoryClient(), trigger _: Trigger,
             now: Date = Date(), labels suppliedLabels: MemoryLabels? = nil,
             gather: Gather? = nil, onlySessions: Set<String>? = nil, immediate: Bool = false,
             requestedAt: ContinuousClock.Instant = .now, onChange: (@Sendable () async -> Void)? = nil) async {
        latest = input
        guard leaseActive else { return }
        var requests = pending?.requests ?? Requests()
        requests.include(onlySessions, at: requestedAt)
        if running {
            pending = (client, onChange ?? pending?.onChange, requests)
            return
        }
        running = true
        defer { running = false }
        await writePass(input, client: client, now: now, suppliedLabels: suppliedLabels, gather: gather,
                        requests: requests, immediate: immediate, onChange: onChange)
        // Runtime can publish a newer observation without requesting a pass. Take the latest input at
        // dispatch, and drain the queue even if the previous pass could not read its settings.
        while let request = pending, let latest {
            pending = nil
            await writePass(latest, client: request.client, now: Date(), suppliedLabels: nil, gather: nil,
                            requests: request.requests, immediate: false, onChange: request.onChange)
        }
    }

    private func writePass(_ input: WorkNoteRunInput, client: any WorkNoteClient, now: Date, suppliedLabels: MemoryLabels?,
                           gather: Gather?, requests: Requests, immediate: Bool, onChange: (@Sendable () async -> Void)?) async {
        let enabled: Bool
        var labels: MemoryLabels
        do {
            enabled = try await client.workNotesEnabled()
            labels = try await labelsStore.workNoteLabels(requestedAt: requests.all, bySession: requests.bySession)
            if let suppliedLabels { labels.excluded.formUnion(suppliedLabels.excluded) }
        } catch { return }
        hasNotes = enabled
        var didAttempt = false
        if hasNotes {
            // Existing notes are retained for fourteen days. Repair their indexed file facts
            // too; the creation window remains seventy-two hours below.
            let eligible = input.records.filter { !input.refreshing.contains($0.id) && requests[$0.id] != nil && Self.eligible($0, labels: labels) && now.timeIntervalSince($0.endedAt!) <= 14 * 86400 && now.timeIntervalSince($0.endedAt!) >= -60 }
                .sorted { $0.endedAt! == $1.endedAt! ? $0.id < $1.id : $0.endedAt! > $1.endedAt! }
            let eligibleIDs = Set(eligible.map(\.id))
            let membersByRoot = Dictionary(grouping: input.records.filter { record in
                eligibleIDs.contains(input.roots[record.id] ?? record.id)
            }, by: { input.roots[$0.id] ?? $0.id })
            // Child runs contribute edits to their parent's one note, including
            // secondary repositories that the parent did not edit directly.
            var parentsBySession: [String: [String: [ChangedFile]]] = [:]
            var paths = Set(eligible.map(\.projectPath))
            for record in eligible {
                let members = membersByRoot[record.id] ?? [record]
                let changes = (EditRollup.files(of: record, members: members) ?? []).filter { $0.tally.wasChanged && $0.path.hasPrefix("/") }
                let byParent = Dictionary(grouping: changes) { file in
                    URL(fileURLWithPath: Wire.canonical(file.path)).deletingLastPathComponent().path
                }
                let ranked = byParent.sorted { $0.value.count == $1.value.count ? $0.key < $1.key : $0.value.count > $1.value.count }
                let selected = Dictionary(uniqueKeysWithValues: ranked.prefix(40).map { ($0.key, $0.value) })
                parentsBySession[record.id] = selected
                paths.formUnion(selected.keys)
            }
            let targetsByPath = (try? await client.workNoteTargets(paths: Array(paths))) ?? [:]
            struct Stored { var last: Double; var observed: Double?; var state: String?; var commands: MemoryJSON?; var filesRevision: String? }
            var stored: [String: [String: Stored]] = [:]
            for target in targetsByPath.values where stored[target.id] == nil {
                var notes: [String: Stored] = [:]
                for value in target.notes.array ?? [] {
                    if let id = value["id"]?.string, let last = value["last_record"]?.number {
                        notes[id] = Stored(last: last, observed: value["observed"]?.number, state: value["state"]?.string, commands: value["commands"], filesRevision: value["files_revision"]?.string)
                    }
                }
                stored[target.id] = notes
            }
            if requests.all != nil {
                writtenModification = writtenModification.filter { eligibleIDs.contains($0.key) }
                writtenWorkingDigest = writtenWorkingDigest.filter { eligibleIDs.contains($0.key) }
                attempts = attempts.filter { eligibleIDs.contains($0.key) }
            }
            var counts: [String: Int] = [:]
            let states = Self.states(input.live)
            for record in eligible {
                guard !Task.isCancelled else { break }
                let members = [record] + (membersByRoot[record.id] ?? []).filter { $0.id != record.id }
                guard let requestedAt = requests[record.id], let ownTarget = targetsByPath[record.projectPath] else { continue }
                let own = ownTarget.id
                func belongsToLaunch(_ target: WorkNoteTarget, parent: String) -> Bool {
                    // Plain directories have no repository marker. Their children
                    // belong to the launch folder until a nested repository begins.
                    target.id == own || (target.id.hasPrefix("folder_") && Wire.under(parent, ownTarget.root))
                }
                var secondary: [String: (target: WorkNoteTarget, files: [ChangedFile])] = [:]
                for (parent, files) in parentsBySession[record.id] ?? [:] {
                    guard let target = targetsByPath[parent] else { continue }
                    guard !belongsToLaunch(target, parent: parent), target.allowsCrossFiling else { continue }
                    secondary[target.id, default: (target, [])].files.append(contentsOf: files)
                }
                let ranked = secondary.values.sorted {
                    $0.files.count == $1.files.count ? $0.target.root < $1.target.root : $0.files.count > $1.files.count
                }
                let targets = [ownTarget] + ranked.prefix(3).map(\.target)
                let noteID = WorkNote.identifier(agent: record.agent.memoryActor, session: record.sessionId)
                // The engine keeps the newest `WorkNote.capacity` notes per project. An older session's note
                // is stored and pruned in the same transaction, is never in `stored`, and was therefore
                // composed and put again on every pass: transcripts re-read, an audit row each time.
                let liveState = states[record.id]
                let observedState: String? = switch liveState {
                case .working: "working"
                case .waiting: "waiting"
                case .ready, nil: "ended"
                case .running: nil
                }
                let state = observedState ?? "ended"
                let changed = HandoffGatherer.transcriptPaths(record.transcriptPath).compactMap {
                    (try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate]) as? Date
                }.max()
                let ended = record.endedAt!.timeIntervalSince1970
                let indexed = HandoffGatherer.indexedInputs(session: record, members: members, now: now)
                let fileOwnership = secondary.mapValues { Set($0.files.map(\.path)) }
                @Sendable func scopedInput(_ input: HandoffInputs, for target: WorkNoteTarget) -> HandoffInputs {
                    var scoped = input
                    if let owned = fileOwnership[target.id] {
                        scoped.files = scoped.files?.filter { owned.contains($0.path) }
                    }
                    return scoped
                }
                let fileRevisions = Dictionary(uniqueKeysWithValues: targets.map { target in
                    let fields = WorkNoteComposer.fileFields(scopedInput(indexed, for: target), root: target.root)
                    return (target.id, WorkNote.filesRevision(.object(fields)))
                })
                let recent = now.timeIntervalSince(record.endedAt!) <= 72 * 3600
                // The composer omits partial counts. Only schedule corrections it can publish.
                let commands = record.transcriptFullyParsed ? record.commandExecutions : nil
                let writable = targets.filter { target in
                    guard let notes = stored[target.id], counts[target.id, default: 0] < 5,
                          ended > target.clearedAt else { return false }
                    guard let note = notes[noteID] else {
                        guard recent else { return false }
                        return notes.count < WorkNote.capacity || ended > (notes.values.map(\.last).min() ?? 0)
                    }
                    let filesChanged = note.filesRevision.map { $0 != fileRevisions[target.id] } ?? false
                    if ended > note.last { return recent }
                    // A live PID alone cannot settle a previously observed turn or permission prompt.
                    if observedState == nil, note.state == "working" || note.state == "waiting" { return false }
                    if ended < note.last {
                        // A pre-existing note written before `away_summary` recaps stopped advancing
                        // `last_record` can have `note.last > ended` for the same turn (and `putWorkNote`
                        // rejects any smaller `last_record` as "older"). Allow same-turn updates when
                        // concrete facts differ; after gathering we also verify no newer turn exists
                        // past `ended` before replacing with `last_record = max(composed, note.last)`.
                        guard note.last <= now.timeIntervalSince1970 + 60 else { return false }
                        if !recent { return filesChanged }
                        if let commands, commands.workNoteValue != note.commands { return true }
                        if let observedState, let previous = note.state, observedState != previous { return true }
                        return filesChanged
                    }
                    if !recent { return filesChanged }
                    if let commands, commands.workNoteValue != note.commands { return true }
                    if let observedState, let previous = note.state, observedState != previous { return true }
                    // Parser corrections and newly indexed child edits need not advance the
                    // parent's transcript clock. Compare the same scoped facts we will publish.
                    if filesChanged { return true }
                    guard state != "working", let changed, let observed = note.observed else { return false }
                    return changed.timeIntervalSince1970 > observed + 5 && writtenModification[record.id]?[target.id] != changed
                }
                guard !writable.isEmpty, await labelsStore.exclusionUnchanged(record.id, since: requestedAt) else { continue }
                let last = max(record.endedAt!, changed ?? record.endedAt!)
                if !immediate, let attempt = attempts[record.id], now.timeIntervalSince(attempt.at) < minimumInterval {
                    // A newly ended turn must survive the rate limit without another
                    // record or rescan. The same failed observation is never queued.
                    if last > attempt.record || state != attempt.state || fileRevisions != attempt.files || commands != attempt.commands {
                        await schedule(record.id, after: max(minimumInterval - now.timeIntervalSince(attempt.at), quietSeconds - now.timeIntervalSince(last)),
                                       requestedAt: requestedAt, client: client, onChange: onChange)
                    }
                    continue
                }
                if !immediate, now.timeIntervalSince(last) < quietSeconds {
                    await schedule(record.id, after: quietSeconds - now.timeIntervalSince(last), requestedAt: requestedAt, client: client, onChange: onChange)
                    continue
                }
                let previousAttempt = attempts[record.id]
                attempts[record.id] = Attempt(at: now, record: last, state: state, files: fileRevisions, commands: commands)
                let waiting: String?
                if let liveState, case .waiting(let reason, _) = liveState { waiting = reason } else { waiting = nil }
                let noteGit = await gitForNote(record, members: members, previous: input.git)
                guard await labelsStore.exclusionUnchanged(record.id, since: requestedAt),
                      sourceIsCurrent(record, state: liveState), !Task.isCancelled else {
                    attempts[record.id] = previousAttempt
                    continue
                }
                let composed: HandoffInputs?
                if let gather { composed = await gather(record, members, noteGit, waiting, now) }
                else { composed = await HandoffGatherer.gather(session: record, members: members, git: noteGit, waitingFor: waiting, now: now) }
                if Task.isCancelled { attempts[record.id] = previousAttempt; continue }
                guard let composed else { continue }
                let submission = WorkNoteSubmission(session: record, requestedAt: requestedAt, labels: labelsStore)
                var wroteAny = false
                for project in writable {
                    // Gathering and a preceding destination's put both suspend this actor.
                    // Check independently edited labels before checking the latest source.
                    guard leaseActive, await labelsStore.exclusionUnchanged(record.id, since: requestedAt),
                          sourceIsCurrent(record, state: liveState), !Task.isCancelled else {
                        if !wroteAny { attempts[record.id] = previousAttempt }
                        break
                    }
                    let filedAs = project.id == own ? "started_here" : "changed_files_here"
                    // A linked worktree shares the store, but its files are relative
                    // to the resolved launch boundary rather than the registry root.
                    let root = project.root
                    var scoped = scopedInput(composed, for: project)
                    if latest?.checkGitForEdits != true { scoped.git = GitSnapshot(unavailable: .switchedOff) }
                    // A cross-filed copy lists only its root's files. The launch note keeps every changed
                    // file under the launch root, nested repositories included: that folder reads its own
                    // copy of a note first, so a file listed only in a nested copy was never shown there.
                    // The composer enforces canonical containment at this boundary.
                    var payload = WorkNoteComposer.make(scoped, root: root, state: state, filedAs: filedAs,
                                                        catchUp: record.endedAt! < startedAt)
                    if let prior = stored[project.id]?[noteID], ended < prior.last {
                        // Never overwrite a genuinely newer turn with a stale SessionRecord.
                        let transcriptTurnAt = [composed.last.prompt?.at, composed.last.reply?.at]
                            .compactMap { $0?.timeIntervalSince1970 }.max()
                        if let transcriptTurnAt, transcriptTurnAt > ended { continue }
                        if var fields = payload.object {
                            let composedLast = fields["last_record"]?.number ?? ended
                            fields["last_record"] = .number(max(composedLast, prior.last))
                            let ceiling = max(now.timeIntervalSince1970, Date().timeIntervalSince1970) + 59
                            if let priorObserved = prior.observed,
                               let currentObserved = fields["observed"]?.number,
                               currentObserved <= priorObserved,
                               priorObserved + 0.001 <= ceiling {
                                fields["observed"] = .number(priorObserved + 0.001)
                            }
                            payload = .object(fields)
                        }
                    }
                    if filedAs == "changed_files_here", payload["files"]?.array?.isEmpty != false { continue }
                    let workingDigest = state == "working" ? Self.workingContentDigest(payload) : nil
                    if let workingDigest, stored[project.id]?[noteID]?.state == "working",
                       writtenWorkingDigest[record.id]?[project.id] == workingDigest {
                        continue
                    }
                    do {
                        // The client may have queued behind other work. Final eligibility
                        // and the put share one non-suspending turn on the labels store.
                        guard let written = try await client.putWorkNote(root: root, note: payload, submission: submission) else {
                            if !wroteAny { attempts[record.id] = previousAttempt }
                            break
                        }
                        if let changed {
                            writtenModification[record.id, default: [:]][project.id] = changed
                        }
                        if let workingDigest {
                            writtenWorkingDigest[record.id, default: [:]][project.id] = workingDigest
                        } else {
                            writtenWorkingDigest[record.id]?[project.id] = nil
                        }
                        if project.id == own, let id = written["id"]?.string {
                            if sessionNotes.count >= 256 { sessionNotes.removeAll(keepingCapacity: true) }
                            sessionNotes[record.id] = id
                        }
                        results[project.id] = Result(at: now, agent: record.agent.displayName, error: nil)
                    } catch { results[project.id] = Result(error: error.localizedDescription, root: root, failures: (results[project.id]?.failures ?? 0) + 1) }
                    counts[project.id, default: 0] += 1
                    didAttempt = true
                    wroteAny = true
                }
            }
        }
        if didAttempt { await onChange?() }
    }
    private func schedule(_ id: String, after seconds: Double, requestedAt: ContinuousClock.Instant,
                          client: any WorkNoteClient, onChange: (@Sendable () async -> Void)?) async {
        if let prior = timers[id] {
            if await labelsStore.exclusionUnchanged(id, since: prior.requestedAt) { return }
            prior.task.cancel()
        }
        let task = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0.1, min(seconds, 72 * 3600)))) } catch { return }
            await self?.quietEnded(id, requestedAt: requestedAt, client: client, onChange: onChange)
        }
        timers[id] = (requestedAt, task)
    }
    private func quietEnded(_ id: String, requestedAt: ContinuousClock.Instant, client: any WorkNoteClient,
                            onChange: (@Sendable () async -> Void)?) async {
        guard timers[id]?.requestedAt == requestedAt else { return }
        timers[id] = nil
        guard leaseActive else { return }
        if await labelsStore.exclusionUnchanged(id, since: requestedAt), let latest {
            await run(latest, client: client, trigger: .quiet, onlySessions: [id], requestedAt: requestedAt, onChange: onChange)
        }
    }
}
