import Foundation

// MARK: - Asking git about the files the sessions changed (HANDOFF_PLAN T99)

extension AppModel {
    /// What the scan's git phase did, as its line says it.
    enum GitPhaseOutcome: Sendable, Equatable {
        case asked(String)
        /// Nothing was run, and why: the switch is off, or there is no git to run.
        case notAsked(String)
    }

    /// The git to run, found once per launch. Never `/usr/bin/git` itself: see `GitTool`.
    func resolveGitTool() async -> String? {
        if let known = gitTool { return known }
        let found = await gitToolResolver()
        gitTool = .some(found)
        return found
    }

    /// One git pass at a time. A scan's pass and the inspector's **Check again** both start from the snapshot and
    /// write it back; run together, the later write would drop what the earlier one learned.
    private func afterEarlierGitPass<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T {
        let earlier = gitQueue
        let task = Task { @MainActor () -> T in
            await earlier?.value
            return await work()
        }
        gitQueue = Task { _ = await task.value }
        return await task.value
    }

    /// The longest a scan waits for the git pass. `GitPass.budget` stops new checkouts being started; this is for what
    /// no timeout inside the pass can end — a file on a share that has stopped answering, where looking for the file
    /// itself never returns. The scan goes on without the answer, and says so.
    nonisolated static let gitPassDeadline: TimeInterval = 150

    /// `work`'s value, or nil when it has not arrived within `seconds`. The work is not cancelled — a blocked system
    /// call cannot be — it is no longer waited for.
    nonisolated static func within<T: Sendable>(seconds: TimeInterval, _ work: @escaping @Sendable () async -> T) async -> T? {
        let once = Shell.OnceFlag()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let timer = Task.detached(priority: .utility) {
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                if once.claim() { continuation.resume(returning: nil) }
            }
            Task.detached(priority: .utility) {
                let value = await work()
                timer.cancel()
                if once.claim() { continuation.resume(returning: value) }
            }
        }
    }

    /// The scan's pass: every session of the last 30 days that changed a file, its checkouts asked once each.
    func askGit(index: SessionIndex, force: Bool) async -> GitPhaseOutcome {
        guard preferences.checkGitForEdits else { return await gitUnavailable(.switchedOff) }
        guard let tool = await resolveGitTool() else { return await gitUnavailable(.gitMissing) }
        let records = index.sessions
        let roots = recordedFacts.roots.isEmpty ? RunRoots.map(records) : recordedFacts.roots
        return await afterEarlierGitPass { [weak self] in
            guard let self else { return .notAsked("") }
            let previous = self.git
            let result = await Self.within(seconds: Self.gitPassDeadline) {
                await GitPass.run(EditFacts.askings(records, roots: roots), previous: previous, force: force, run: GitPass.runner(git: tool))
            }
            // No answer in time: what was known before stands, with the times it was read at.
            guard let result else { return .notAsked(HandoffCopy.reason(.timedOut)) }
            // Switched off while the pass ran: its answer is not put back over "git not checked".
            guard self.preferences.checkGitForEdits else { return await self.gitUnavailable(.switchedOff) }
            self.git = result.snapshot
            await self.prepareEditFacts()
            return .asked(HandoffCopy.phaseDetail(asked: result.asked, kept: result.kept, uncommitted: self.editFacts.uncommittedSessions))
        }
    }

    private func gitUnavailable(_ why: GitNotChecked) async -> GitPhaseOutcome {
        git = GitSnapshot(unavailable: why)
        await prepareEditFacts()
        return .notAsked(HandoffCopy.reason(why))
    }

    /// The facts the chips, the Projects line, the Doctor's card and the report read, from the index and `git`.
    func rebuildEditFacts(now: Date = Date()) {
        editFacts = EditFacts.build(sessions.sessions, roots: recordedFacts.roots.isEmpty ? nil : recordedFacts.roots, git: git, now: now)
    }

    /// Git may answer during navigation or another session publication. Build off-main and publish only
    /// against the same records and git answer; an older request never replaces a newer one.
    private func prepareEditFacts(now: Date = Date()) async {
        editFactsGeneration &+= 1
        let generation = editFactsGeneration
        while !Task.isCancelled {
            let snapshot = sessionState.snapshot, version = sessionState.version, git = git
            let work = Task.detached(priority: .userInitiated) {
                EditFacts.build(snapshot.index.sessions, roots: snapshot.presentation.facts.roots.isEmpty ? nil : snapshot.presentation.facts.roots,
                                git: git, now: now)
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, generation == editFactsGeneration else { return }
            guard version == sessionState.version, git == self.git else { continue }
            editFacts = result
            return
        }
    }

    /// The record ids a Sessions chip lets through. Every chip but one is a fact of the records alone; *Edits
    /// uncommitted* is git's answer, as of the last check.
    func chipMatches(_ chip: SessionChip) -> Set<String> {
        chip == .editsUncommitted ? editFacts.uncommitted : (recordedFacts.chipMatches[chip] ?? [])
    }

    /// A session and the runs it spawned, as one list of changed files; nil when none of them was read for edits.
    func changedFiles(of session: SessionRecord) -> (files: [ChangedFile], unreadRuns: Int, unplacedEdits: Int, beyondCap: Int, incomplete: Bool)? {
        let members = [session] + treeMembers(of: session).filter { $0.id != session.id }
        guard let files = EditRollup.files(of: session, members: members) else { return nil }
        let located = files.filter(\.tally.wasChanged).count
        let minimum = max(located, members.compactMap(\.filesChanged).max() ?? 0)
        let capped = members.contains { ($0.fileEditsBeyondCap ?? 0) > 0 }
        let unread = EditRollup.unreadRuns(of: session, members: members)
        let unplaced = members.reduce(0) { $0 + ($1.fileEditsUnplaced ?? 0) }
        return (files, unread, unplaced, capped ? minimum - located : 0,
                unread > 0 || unplaced > 0 || (members.count > 1 && capped))
    }

    /// The records under `session`, itself included. A spawned run is its own tree: its row is about the run.
    func treeMembers(of session: SessionRecord) -> [SessionRecord] {
        let roots = recordedFacts.roots
        // An orphan or cycle member is a visible root even though its stored parent link marks it as a run.
        guard !session.isChild || roots[session.id] == session.id else { return [session] }
        return sessions.sessions.filter { (roots[$0.id] ?? $0.id) == session.id }
    }

    /// Whether the inspector should ask git again for `session` as it opens: nothing asked yet, or an answer older
    /// than `GitPass.staleAfter`.
    func gitIsStale(for files: [ChangedFile], now: Date = Date()) -> Bool {
        guard preferences.checkGitForEdits, git.unavailable == nil else { return false }
        var asked = false
        for file in files where file.tally.wasChanged && file.tally.place.isCheckedWithGit {
            let answer = git.state(of: file.path, tally: file.tally)
            if case .notChecked(.notAsked) = answer.state { return true }
            if let at = answer.at {
                asked = true
                if now.timeIntervalSince(at) > GitPass.staleAfter { return true }
            }
        }
        return !asked && files.contains { $0.tally.wasChanged && $0.tally.place.isCheckedWithGit && git.locations[$0.path] == nil }
    }

    /// Asks git again about one session's files — **Check again**, and the inspector opening on an old answer. The
    /// session may be older than the scan's window: this is where its files are first asked about. Only the checkouts
    /// its files are in are asked, each about every file a scan would ask it about too, so one answer with one time
    /// replaces the checkout's last.
    func checkGit(for session: SessionRecord) async {
        guard preferences.checkGitForEdits, !gitChecksInFlight.contains(session.id),
              let files = changedFiles(of: session)?.files, files.contains(where: \.tally.wasChanged) else { return }
        gitChecksInFlight.insert(session.id)
        defer { gitChecksInFlight.remove(session.id) }
        guard let tool = await resolveGitTool() else {
            git = GitSnapshot(unavailable: .gitMissing)
            await prepareEditFacts()
            await refreshLiveFindings()
            return
        }
        await afterEarlierGitPass { [weak self] in
            guard let self, self.preferences.checkGitForEdits else { return }
            let previous = self.git
            let records = self.sessions.sessions
            let roots = self.recordedFacts.roots.isEmpty ? RunRoots.map(records) : self.recordedFacts.roots
            let currentSession = self.sessions.record(id: session.id) ?? session
            let currentFiles = self.changedFiles(of: currentSession)?.files ?? files
            let asking = GitPass.Asking(session: currentSession.id, at: currentSession.endedAt ?? currentSession.startedAt ?? Date(),
                                        files: Dictionary(currentFiles.map { ($0.path, $0.tally) }, uniquingKeysWith: +))
            let runner = self.gitRunnerFactory?(tool) ?? GitPass.runner(git: tool)
            let result = await Self.within(seconds: Self.gitPassDeadline) {
                let askings = EditFacts.askings(records, roots: roots).filter { $0.session != asking.session } + [asking]
                return await GitPass.run(askings, previous: previous, force: true, run: runner, only: [asking.session])
            }
            guard let result, self.preferences.checkGitForEdits else { return }
            self.git = result.snapshot
            await self.prepareEditFacts()
            await self.refreshLiveFindings()
        }
    }
}
