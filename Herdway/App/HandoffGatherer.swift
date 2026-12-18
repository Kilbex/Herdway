import Foundation

/// A due note's bounded Git read. Its snapshot never replaces the app's wider checkout coverage.
enum WorkNoteGit {
    static func read(files: [ChangedFile], previous: GitSnapshot,
                     resolve: @escaping @Sendable () async -> String?, deadline: TimeInterval = 8,
                     runnerFactory: @escaping @Sendable (String) -> GitRunner = GitPass.runner,
                     locate: @escaping @Sendable (String, Bool) -> GitLocation = { GitLocator.locate($0, insideProject: $1) },
                     isLocal: @escaping @Sendable (String) -> Bool = GitLocator.isLocal) async -> GitSnapshot {
        let selected = files.filter { $0.tally.wasChanged && $0.tally.place.isCheckedWithGit }
        guard !selected.isEmpty else { return GitSnapshot() }
        guard deadline.isFinite, deadline > 0 else { return GitSnapshot(unavailable: .timedOut) }
        let started = DispatchTime.now().uptimeNanoseconds
        let remaining: @Sendable () -> TimeInterval = {
            max(0, deadline - Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000)
        }
        let result = await AppModel.within(seconds: deadline) {
            guard let tool = await resolve() else { return GitSnapshot(unavailable: .gitMissing) }
            guard remaining() > 0 else { return GitSnapshot(unavailable: .timedOut) }
            let paths = Set(selected.map(\.path))
            let locations = previous.locations.filter { paths.contains($0.key) }
            let roots = Set(locations.values.compactMap { $0.location.root })
            var cache = GitSnapshot(locations: locations, checkouts: previous.checkouts.filter { roots.contains($0.key) })
            for file in selected {
                // The shared signature rounds edit times to seconds. A newer subsecond
                // edit still invalidates an answer obtained before that edit.
                if let root = locations[file.path]?.location.root, let old = cache.checkouts[root],
                   let edited = file.tally.changedAt, edited > old.checkedAt { cache.checkouts[root] = nil }
            }
            let runner = runnerFactory(tool)
            let bounded: GitRunner = { arguments, folder, timeout in
                let left = remaining()
                guard left > 0 else { return ShellResult(status: 15, stdout: Data(), stderr: Data(), timedOut: true, duration: 0) }
                return await runner(arguments, folder, min(timeout, left))
            }
            let now = Date()
            let asking = GitPass.Asking(session: "work-note", at: now,
                files: Dictionary(selected.map { ($0.path, $0.tally) }, uniquingKeysWith: +))
            let read = await GitPass.run([asking], previous: cache, force: false, run: bounded,
                budget: remaining(), locate: { path, inside in
                    remaining() > 0 ? locate(path, inside) : .notChecked(.timedOut)
                }, isLocal: { remaining() > 0 && isLocal($0) }, now: now)
            return remaining() > 0 ? read.snapshot : GitSnapshot(unavailable: .timedOut)
        }
        return result ?? GitSnapshot(unavailable: .timedOut)
    }
}

/// The two existing end reads, shared by pasteboard and owner-enabled work notes.
/// Inputs are immutable index/Git values; every file read runs off the main actor.
enum HandoffGatherer {
    /// File facts from the index only; shared by refresh decisions and note composition.
    static func indexedInputs(session: SessionRecord, members: [SessionRecord], now: Date = Date()) -> HandoffInputs {
        let files = EditRollup.files(of: session, members: members)
        let coverage = files.map { _ in
            HandoffInputs.FileCoverage(unreadRuns: EditRollup.unreadRuns(of: session, members: members),
                unplacedEdits: members.reduce(0) { $0 + ($1.fileEditsUnplaced ?? 0) },
                pathsCapped: members.contains { ($0.fileEditsBeyondCap ?? 0) > 0 },
                incomplete: members.count > 1 && members.contains { ($0.fileEditsBeyondCap ?? 0) > 0 })
        }
        return HandoffInputs(session: session, files: files, fileCoverage: coverage, now: now)
    }
    static func transcriptPaths(_ path: String) -> [String] {
        if path.hasSuffix(".db") || path.hasSuffix(".pb") {
            return [path, path + "-wal"] + (AntigravityConversations.transcript(forConversation: path).map { [$0.path] } ?? [])
        }
        let plain = path.hasSuffix(".zst") ? String(path.dropLast(4)) : path
        return [plain, plain + ".zst"]
    }
    static func transcript(_ path: String) -> String? {
        transcriptPaths(path).first { candidate in
            guard candidate.hasSuffix(".jsonl") || candidate.hasSuffix(".jsonl.zst"),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: candidate) else { return false }
            return attributes[.type] as? FileAttributeType == .typeRegular
        }
    }
    static func gather(session: SessionRecord, members: [SessionRecord], git: GitSnapshot,
                       waitingFor: String? = nil, now: Date = Date()) async -> HandoffInputs? {
        let worker = Task.detached(priority: .utility) { () -> HandoffInputs? in
            guard !Task.isCancelled else { return nil }
            var input = indexedInputs(session: session, members: members, now: now)
            var readable = session
            if session.agent != .antigravity, let path = transcript(session.transcriptPath) { readable.transcriptPath = path }
            let last = LastWordsReader.read(readable, limit: LastWordsReader.noteWalkLimit)
            let ending = session.lastTurnEnding
            let words = ending.flatMap { e in e.kind == .stoppedByYou ? nil : RecordWords.load(readable, positions: [e.record]).sentences[e.record] }
            guard !Task.isCancelled else { return nil }
            input.git = git; input.last = last
            input.endingWords = words ?? ending?.message; input.waitingFor = waitingFor
            return input
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }
}
