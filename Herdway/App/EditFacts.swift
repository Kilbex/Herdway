import Foundation

// MARK: - What the sessions changed, and what git says now (HANDOFF_PLAN T98, T99)
//
// The index keeps what each session's edit tools recorded changing; the git pass keeps what git says about those
// files now. The questions the Sessions chips, the Projects line, the Doctor's card and the diagnostic report ask are
// about many sessions at once — which of them have a file still uncommitted, how many files a project's agents
// changed in a month. Each is a pure function of the records, the git snapshot and a clock, built here when either
// changes and never in a view body.

/// One project's changed files over the last 30 days, with git's word where it was asked.
struct ProjectEditFacts: Sendable, Equatable {
    /// Distinct files the project's sessions and their runs changed, and the sessions that changed any.
    var files = 0
    var sessions = 0
    /// The three files changed most often, with how many sessions changed each.
    var topFiles: [String] = []
    var topCounts: [Int] = []
    /// Distinct files still modified or untracked as of the last check, and the sessions they belong to, newest first.
    var uncommittedFiles = 0
    var uncommittedSessions: [String] = []
    /// When git was last asked about any of them; nil when it was not.
    var checkedAt: Date? = nil
    /// Why git said nothing, when it said nothing about any of them.
    var notChecked: GitNotChecked? = nil
    /// Files git was not asked about or gave no answer for. "None uncommitted" is a claim about every file the line
    /// counts, so it is made only when this is zero.
    var notCheckedFiles = 0
    var incompleteSessions = 0
}

/// A session whose last turn did not finish and that left changed files uncommitted: the Doctor's card (T99).
struct StoppedWithEdits: Sendable, Equatable, Identifiable {
    var id: String { session }
    /// The session's record id.
    var session: String
    var agent: AgentKind
    var sessionId: String
    var project: String
    var ending: TurnEnding
    /// The uncommitted files, most lines changed first, and the checkout the first of them is in.
    var files: [String]
    var checkout: String?
    var checkedAt: Date?
    var resumeLine: String?
}

struct EditFacts: Sendable, Equatable {
    /// How far back a scan asks git: the Projects line's own window.
    static let days = ProjectRecordFacts.days
    /// The Doctor's card looks this far back: an uncommitted file from a session stopped a month ago is history.
    static let doctorDays = 7
    /// The diagnostic report's window for what was changed.
    static let reportDays = BypassedSessions.days

    /// Top-level session → what git says about its files. Only sessions inside `days` that changed a file.
    var states: [String: EditsState] = [:]
    /// The record ids the *Edits uncommitted* chip lets through: the sessions, and the runs under them.
    var uncommitted: Set<String> = []
    var projects: [String: ProjectEditFacts] = [:]
    var stopped: [StoppedWithEdits] = []
    /// The report's two lines, counts only: per agent the files changed and the sessions that changed any over
    /// `reportDays`, the changed files outside their session's project, and what is uncommitted now.
    var reportFiles: [AgentKind: Int] = [:]
    var reportSessions: [AgentKind: Int] = [:]
    var reportOutsideProject = 0
    var reportIncompleteSessions = 0
    var uncommittedSessions = 0
    var uncommittedFiles = 0
    /// Sessions of the window whose files git gave no answer about: counted beside the uncommitted ones wherever
    /// a zero would otherwise read as "nothing is uncommitted".
    var notCheckedSessions = 0
    var checkedAt: Date? = nil
    var unavailable: GitNotChecked? = nil

    /// The sessions a scan asks git about: every top-level session inside the window that changed a file, with the
    /// runs it spawned folded in.
    static func askings(_ records: [SessionRecord], roots: [String: String], now: Date = Date(), days: Int = EditFacts.days) -> [GitPass.Asking] {
        let since = now.addingTimeInterval(-Double(days) * 86_400)
        return trees(records, roots: roots).compactMap { tree -> GitPass.Asking? in
            guard let anchor = Self.anchor(tree.root), anchor >= since,
                  let files = EditRollup.files(of: tree.root, members: tree.members), files.contains(where: \.tally.wasChanged) else { return nil }
            return GitPass.Asking(session: tree.root.id, at: anchor,
                                  files: Dictionary(files.map { ($0.path, $0.tally) }, uniquingKeysWith: +))
        }
    }

    /// When a session counts as having been worked in: its last record, so one begun five weeks ago and still going
    /// yesterday is inside the 30 days — the files it changed yesterday are what git is asked about.
    static func anchor(_ record: SessionRecord) -> Date? { record.endedAt ?? record.startedAt }

    /// Each top-level session with every record under it.
    static func trees(_ records: [SessionRecord], roots: [String: String]) -> [(root: SessionRecord, members: [SessionRecord])] {
        var members: [String: [SessionRecord]] = [:]
        var order: [SessionRecord] = []
        for r in records {
            let root = roots[r.id] ?? r.id
            if root == r.id { order.append(r) }
            members[root, default: []].append(r)
        }
        return order.map { ($0, members[$0.id] ?? [$0]) }
    }

    static func build(_ records: [SessionRecord], roots: [String: String]? = nil, git: GitSnapshot, now: Date = Date()) -> EditFacts {
        let roots = roots ?? RunRoots.map(records)
        var facts = EditFacts()
        facts.checkedAt = git.checkedAt
        facts.unavailable = git.unavailable
        let since = now.addingTimeInterval(-Double(days) * 86_400)
        let reportSince = now.addingTimeInterval(-Double(reportDays) * 86_400)
        let doctorSince = now.addingTimeInterval(-Double(doctorDays) * 86_400)
        struct ProjectWork {
            var files = Set<String>(), sessions = 0, uncommitted = Set<String>(), unanswered = Set<String>(), perFile: [String: Int] = [:]
            var incompleteSessions = 0
            var uncommittedSessions: [(id: String, at: Date)] = []
            var checkedAt: Date?, notChecked: GitNotChecked?, answered = false
        }
        var projects: [String: ProjectWork] = [:]
        var reportPaths: [AgentKind: Set<String>] = [:]
        // Files, as `reportFiles` counts them: summed per session, a `~/.zshrc` ten sessions changed read "outside the
        // project 10" beside a total that counted it once.
        var outsidePaths = Set<String>()
        var uncommittedPaths = Set<String>()
        for tree in trees(records, roots: roots) {
            let root = tree.root
            guard let anchor = Self.anchor(root), anchor >= reportSince,
                  let files = EditRollup.files(of: root, members: tree.members) else { continue }
            let changed = files.filter(\.tally.wasChanged)
            let incomplete = FileEditCoverage.isIncomplete(tree.members)
            let hasChanges = tree.members.contains { ($0.filesChanged ?? 0) > 0 }
            guard hasChanges || incomplete else { continue }
            reportPaths[root.agent, default: []].formUnion(changed.map(\.path))
            if hasChanges { facts.reportSessions[root.agent, default: 0] += 1 }
            if incomplete { facts.reportIncompleteSessions += 1 }
            outsidePaths.formUnion(changed.filter { $0.tally.place != .insideProject && $0.tally.place != .agentHome }.map(\.path))
            guard anchor >= since else { continue }
            let state = EditsState.of(changed, snapshot: git, incompleteRecords: incomplete)
            facts.states[root.id] = state
            if case .notChecked = state { facts.notCheckedSessions += 1 }
            else if incomplete { facts.notCheckedSessions += 1 }
            let project = root.associatedProjectPath ?? ""
            var work = projects[project] ?? ProjectWork()
            if hasChanges { work.sessions += 1 }
            if incomplete { work.incompleteSessions += 1 }
            var mine: [ChangedFile] = []
            for file in changed {
                work.files.insert(file.path)
                work.perFile[file.path, default: 0] += 1
                let answer = git.state(of: file.path, tally: file.tally)
                if let at = answer.at { work.checkedAt = max(work.checkedAt ?? at, at) }
                if answer.state.wasAnswered { work.answered = true }
                if case .notChecked(let why) = answer.state {
                    work.unanswered.insert(file.path)
                    if work.notChecked == nil { work.notChecked = why }
                }
                if answer.state.isUncommitted {
                    work.uncommitted.insert(file.path)
                    uncommittedPaths.insert(file.path)
                    mine.append(file)
                }
            }
            if !mine.isEmpty {
                work.uncommittedSessions.append((root.id, anchor))
                facts.uncommittedSessions += 1
                for member in tree.members { facts.uncommitted.insert(member.id) }
                // The card: a session whose last turn stopped early, inside the Doctor's own window.
                if let ending = root.lastTurnEnding, ending.kind != .finished, anchor >= doctorSince {
                    let first = git.locations[mine[0].path]?.location.root
                    let at = mine.compactMap { git.state(of: $0.path, tally: $0.tally).at }.max()
                    facts.stopped.append(StoppedWithEdits(session: root.id, agent: root.agent, sessionId: root.sessionId, project: root.associatedProjectPath ?? "",
                                                          ending: ending, files: mine.map(\.path), checkout: first, checkedAt: at,
                                                          resumeLine: SessionResume.line(for: root)))
                }
            }
            if !project.isEmpty { projects[project] = work }
        }
        for (agent, paths) in reportPaths { facts.reportFiles[agent] = paths.count }
        facts.reportOutsideProject = outsidePaths.count
        facts.uncommittedFiles = uncommittedPaths.count
        for (project, work) in projects {
            let top = work.perFile.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(3)
            facts.projects[project] = ProjectEditFacts(
                files: work.files.count, sessions: work.sessions, topFiles: top.map(\.key), topCounts: top.map(\.value),
                uncommittedFiles: work.uncommitted.count,
                uncommittedSessions: work.uncommittedSessions.sorted { ($0.at, $0.id) > ($1.at, $1.id) }.map(\.id),
                checkedAt: work.checkedAt, notChecked: work.answered ? nil : work.notChecked, notCheckedFiles: work.unanswered.count,
                incompleteSessions: work.incompleteSessions)
        }
        facts.stopped.sort { ($0.ending.at ?? .distantPast, $0.session) > ($1.ending.at ?? .distantPast, $1.session) }
        return facts
    }
}

// MARK: - The words (HANDOFF_PLAN §4 copy)
//
// Every sentence the Files column, the two chips, the Changed block, the Projects line, the Doctor's card and the
// report's lines print is built here, from values, so one test can hold all of it to this cycle's first rule: two
// facts, two sources, never one cause. The words broke, damaged, corrupted, forgot, lost and safe appear in none of it,
// and nor do *left behind* or *saved*: a file is uncommitted, untracked, ignored by git or gone, in git's own sense.

enum HandoffCopy {
    // MARK: git's word

    /// "as of 10:42 AM", or with its day when the check was not today.
    static func asOf(_ at: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        calendar.isDate(at, inSameDayAs: now) ? "as of \(Format.clock(at, calendar: calendar))" : "as of \(Format.shortDate(at, now: now, calendar: calendar))"
    }

    /// Why git was not asked, as the end of a sentence that begins "git not checked".
    static func reason(_ why: GitNotChecked) -> String {
        switch why {
        case .switchedOff: "git not checked: Settings ▸ General ▸ Check git for files agents changed is off"
        case .gitMissing: "git not checked: git is not installed on this Mac"
        case .notAsked: "git not asked yet"
        case .incompleteRecords: "git cannot settle this session: some file changes could not be read or located"
        case .folderAccess(let folder): "git not checked: macOS has not granted Herdway your \(folder) folder"
        case .guarded: "git not checked: outside the project, in a place macOS asks about before an app may read it"
        case .notLocal: "git not checked: the checkout is not on this Mac's own disk"
        case .volumeGone: "git not checked: the disk this file is on is not connected"
        case .wholeHome: "git not checked: its checkout is your whole home folder, which Herdway does not walk"
        case .failed(let said): "git not checked: \(said)"
        case .timedOut: "git not checked: git did not answer in time"
        case .gitFolder: "inside the repository's own .git folder"
        case .undated: "clean now; this record carries no time, so git cannot say whether a commit followed"
        }
    }

    /// One file's state in git's own words. `agent` names whose folder an agent's own folder is.
    static func word(_ state: GitFileState, agent: AgentKind, memory: Bool = false) -> String {
        switch state {
        case .committedSince: "committed since"
        case .modified(let deleted): deleted ? "deleted, uncommitted" : "modified, uncommitted"
        case .untracked: "untracked"
        case .ignored: "ignored by git"
        case .cleanNoCommitSince: "clean, no later commit in this branch's history"
        case .fileGone: "file gone"
        case .folderGone: "folder gone"
        case .outsideCheckout: "not in a git checkout"
        case .agentHome: memory ? "in \(agent.displayName)'s memory folder, not in a checkout" : "in \(agent.displayName)'s own folder, not in a checkout"
        case .temporary: "in a temporary folder"
        case .notChecked(let why): reason(why)
        }
    }

    /// The word with its source and time: "modified, uncommitted (git, as of 10:42 AM)". A state that is not git's
    /// answer — a temporary folder, a file that is gone — names no git and, where nothing was read, no time.
    static func wordWithTime(_ state: GitFileState, at: Date?, agent: AgentKind, memory: Bool = false, now: Date = Date()) -> String {
        let said = word(state, agent: agent, memory: memory)
        guard let at else { return said }
        return state.wasAnswered ? "\(said) (git, \(asOf(at, now: now)))" : "\(said) (\(asOf(at, now: now)))"
    }

    // MARK: The Files column

    /// The agents whose edit records are read, as a sentence names them.
    static var agentsRead: String {
        Format.list(AgentKind.allCases.filter { FileEditCoverage.agents.contains($0) }.map(\.displayName))
    }

    static func notReadReason(_ s: SessionRecord) -> String {
        if s.fileEditsUnread == true { return "File changes: not read — the agent may record edits in a new way." }
        if !s.editsAreRead { return "Herdway reads file changes from \(agentsRead) only." }
        if s.agent == .codex, !s.transcriptFullyParsed {
            return "File changes: not read in full — Herdway read this Codex rollout from its end only (it is older than 14 days, or over 60 MB)."
        }
        // The two agents whose conversations are database rows (T102), each with the reasons its reader leaves a
        // conversation unread rather than call it unchanged.
        if s.agent == .antigravity {
            return s.transcriptPath.hasSuffix(".pb")
                ? "File changes: not read — Antigravity stores this conversation encrypted."
                : "File changes: not read — this conversation's database holds no step records Herdway reads."
        }
        if s.agent == .cursor {
            return "File changes: not read — Herdway could not read every message of this Cursor conversation: its store lists it by title only, keeps its messages in an older form, or did not answer."
        }
        return "File changes: not read — Herdway could not read this conversation's records."
    }

    /// The Files cell: the count of distinct files changed, empty for none, "—" where the record was not read.
    /// `inTree` when the table hides spawned runs, so a session's cell counts its runs' files too.
    static func filesCell(_ s: SessionRecord, inTree: Bool) -> (text: String, help: String?, spoken: String) {
        guard s.fileEdits != nil, s.fileEditsUnread != true else { return ("—", notReadReason(s), "File changes not read") }
        let n = (inTree ? s.filesChangedInTree : nil) ?? s.filesChanged ?? 0
        let incomplete = (inTree ? s.fileEditsIncompleteInTree : nil) ?? ((s.fileEditsUnplaced ?? 0) > 0)
        if incomplete {
            let count = n > 0 ? "At least \(Format.count(n, "file")) changed" : "File count incomplete"
            let reason = unplacedEdits(s.fileEditsUnplaced ?? 0)
                ?? "Some spawned runs' file changes could not be read or located."
            return (n > 0 ? "≥" + n.formatted() : "—", count + ". " + reason, count + ". " + reason)
        }
        guard n > 0 else { return ("", nil, "No file changes recorded") }
        var help = "\(Format.count(n, "file")) changed by this session's edit tools" + (inTree && s.childCount > 0 ? " and the runs it spawned" : "")
            + ", as \(s.agent.displayName) recorded it."
        help += " A command that wrote a file is not counted. Details (⌥⌘I) lists them, with what git says about each now."
        return (n.formatted(), help, "\(Format.count(n, "file")) changed")
    }

    // MARK: The Changed block

    /// "Changed 7 files · +312 / −48 lines in Claude Code's patches · 2 created (+140 lines) · 1 in Claude Code's memory folder".
    static func changedHeader(_ files: [ChangedFile], agent: AgentKind, beyondCap: Int = 0, unplaced: Int = 0, incomplete: Bool = false) -> String {
        let summary = EditSummary(Dictionary(files.map { ($0.path, $0.tally) }, uniquingKeysWith: +))
        let total = summary.files + beyondCap
        guard total > 0 else {
            if unplaced > 0 { return "File changes recorded; their locations are unknown" }
            if incomplete { return "No file changes found in the records read" }
            return summary.failedOnly + summary.held > 0 ? "No file changed: \(callsThatChangedNothing(summary))" : "No file changed"
        }
        var parts = [(unplaced > 0 || incomplete ? "Changed at least " : "Changed ") + Format.count(total, "file")]
        if summary.linesAdded + summary.linesRemoved > 0 {
            parts.append("+\(summary.linesAdded.formatted()) / −\(summary.linesRemoved.formatted()) lines in \(agent.displayName)'s patches")
        }
        if summary.created > 0 {
            parts.append("\(summary.created.formatted()) created" + (summary.createdLines > 0 ? " (+\(Format.count(summary.createdLines, "line")))" : ""))
        }
        if summary.deleted > 0 { parts.append("\(summary.deleted.formatted()) deleted") }
        if summary.inMemory > 0 { parts.append("\(summary.inMemory.formatted()) in \(agent.displayName)'s memory folder") }
        else if summary.inAgentHome > 0 { parts.append("\(summary.inAgentHome.formatted()) in \(agent.displayName)'s own folder") }
        if !summary.linesKnown { parts.append("lines not recorded for some") }
        return parts.joined(separator: " · ")
    }

    static func unplacedEdits(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return "\(Format.count(count, "applied edit")) could not be located because the working folder was not recorded. The file count is a minimum; these paths cannot be checked in git."
    }

    private static func callsThatChangedNothing(_ s: EditSummary) -> String {
        var parts: [String] = []
        if s.failedCalls > 0 { parts.append(Format.count(s.failedCalls, "edit") + " failed") }
        if s.held > 0 { parts.append("\(s.held.formatted()) held for review, not written") }
        return parts.joined(separator: ", ")
    }

    /// Claude Code's own count beside the patches', so the two numbers never stand apart: its count adds a created
    /// file's every line, which the patches' does not.
    static func vendorLines(_ s: SessionRecord) -> String? {
        guard s.agent == .claude, let added = s.linesAdded, let removed = s.linesRemoved, added + removed > 0 else { return nil }
        return "Claude Code's own session count: +\(added.formatted()) / −\(removed.formatted()) lines (it counts a created file's every line)."
    }

    /// Runs whose records were not read, said once under the header.
    static func runsNote(spawnedFiles: Int, unreadRuns: Int) -> String? {
        var parts: [String] = []
        if spawnedFiles > 0 { parts.append("\(Format.count(spawnedFiles, "file")) of them by runs this session spawned") }
        if unreadRuns > 0 { parts.append("\(Format.count(unreadRuns, "spawned run")) not read for file changes") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ").prefix(1).uppercased() + parts.joined(separator: " · ").dropFirst() + "."
    }

    /// The path a row prints: under the session's project, the path from there; anywhere else, from the home folder.
    static func displayPath(_ path: String, project: String) -> String {
        let root = project.hasSuffix("/") && project.count > 1 ? String(project.dropLast()) : project
        if root.count > 1, path.hasPrefix(root + "/") { return String(path.dropFirst(root.count + 1)) }
        return FS.abbreviate(path)
    }

    /// "created", "edited ×3", "created, edited ×2", "moved", "deleted" — or what the calls did instead of changing it.
    static func kind(_ t: FileEditTally) -> String {
        var parts: [String] = []
        if t.creates > 0 { parts.append(t.creates > 1 ? "created ×\(t.creates)" : "created") }
        if t.edits > 0 { parts.append(t.edits > 1 ? "edited ×\(t.edits)" : "edited") }
        if t.moves > 0 { parts.append(t.moves > 1 ? "moved ×\(t.moves)" : "moved here") }
        if t.deletes > 0 { parts.append(t.deletes > 1 ? "deleted ×\(t.deletes)" : "deleted") }
        if parts.isEmpty {
            if t.held > 0 { return "held for review, not written" }
            return t.failed > 1 ? "\(t.failed) edits failed" : "edit failed"
        }
        return parts.joined(separator: ", ")
    }

    /// "+41 / −12", "+120" where nothing was removed, "−30" where nothing was added, "lines not recorded" where the
    /// record holds none; nil for a file no call changed.
    static func lines(_ t: FileEditTally) -> String? {
        guard t.wasChanged else { return nil }
        let added = t.linesAdded + t.createdLines
        if added + t.linesRemoved == 0 { return t.linesKnown ? nil : "lines not recorded" }
        let text = [added > 0 ? "+\(added.formatted())" : nil, t.linesRemoved > 0 ? "−\(t.linesRemoved.formatted())" : nil].compactMap { $0 }.joined(separator: " / ")
        return t.linesKnown ? text : text + " (some not recorded)"
    }

    /// The agent's own notes on a file's edits, each said as the agent's: what Claude Code told its model, in the
    /// sense it told it. `userModified` is the person editing the proposed change in the permission dialog — not an
    /// edit they made later.
    static func notes(_ t: FileEditTally, agent: AgentKind) -> [String] {
        var out: [String] = []
        let name = agent.displayName
        if t.userModified > 0 { out.append("you edited the proposed change before accepting it (\(name)'s note)") }
        if t.staleRecovered > 0 { out.append("changed on disk since \(name) read it (its note)") }
        if t.wasChanged, t.failed > 0 { out.append(t.failed > 1 ? "\(t.failed) edits failed" : "1 edit failed") }
        if t.wasChanged, t.held > 0 { out.append("\(t.held.formatted()) held for review, not written") }
        return out
    }

    /// What the row's hover adds: the record's time, and the one note too common to print on every row — a fifth of
    /// this Mac's edit results carry it (399 of 2,015), and it says what was in the model's view, not that anything
    /// is wrong with the file.
    static func rowHelp(_ t: FileEditTally, agent: AgentKind) -> String {
        var parts: [String] = []
        if let at = t.lastAt { parts.append("Last recorded \(Format.date(at)).") }
        if t.contentNotInModelContext > 0 {
            parts.append("On \(Format.count(t.contentNotInModelContext, "edit")) \(agent.displayName) recorded that the file's content was not in the model's context afterwards.")
        }
        // "Failed" is the agent's record of a call that did not go through, whoever stopped it.
        if t.failed > 0 { parts.append("A failed edit is one \(agent.displayName) recorded as an error or as declined.") }
        return parts.joined(separator: " ")
    }

    /// One row as a line: "Sources/A.swift · edited ×3 · +41 / −12 · modified, uncommitted (git, as of 10:42 AM)".
    static func row(_ file: ChangedFile, project: String, agent: AgentKind, git: (state: GitFileState, at: Date?), now: Date = Date()) -> String {
        var parts = [displayPath(file.path, project: project), kind(file.tally)]
        if let lines = lines(file.tally) { parts.append(lines) }
        parts += notes(file.tally, agent: agent)
        if file.tally.wasChanged { parts.append(wordWithTime(git.state, at: git.at, agent: agent, memory: file.tally.memory > 0, now: now)) }
        return parts.joined(separator: " · ")
    }

    /// What VoiceOver reads for a row: path, kind, lines, git's word, its time — in that order.
    static func rowSpoken(_ file: ChangedFile, project: String, agent: AgentKind, git: (state: GitFileState, at: Date?), now: Date = Date()) -> String {
        var parts = [displayPath(file.path, project: project), kind(file.tally)]
        if let lines = lines(file.tally) {
            parts.append(lines.replacingOccurrences(of: "+", with: "plus ").replacingOccurrences(of: "−", with: "minus ").replacingOccurrences(of: " / ", with: ", "))
        }
        parts += notes(file.tally, agent: agent)
        if file.tally.wasChanged {
            parts.append(word(git.state, agent: agent, memory: file.tally.memory > 0))
            if let at = git.at { parts.append((git.state.wasAnswered ? "git, " : "") + asOf(at, now: now)) }
        }
        return parts.joined(separator: ", ")
    }

    static func moreRows(_ n: Int) -> String { "and \(n.formatted()) more" }

    /// One line for an agent whose records are not read for how its turns went (L30) — and whether its edit records are.
    static func recordsNotRead(_ s: SessionRecord) -> String {
        let name = s.agent.displayName
        if s.agent == .antigravity { return "Herdway has no readable conversation steps for this session's turn endings or commands." }
        return s.editsAreRead
            ? "Herdway reads \(name)'s file changes. Turn endings, approval prompts and commands are unavailable."
            : "Herdway has no reader for \(name)'s turn endings, approval prompts, commands or file changes."
    }

    // MARK: Show in conversation, for a file

    static func editsPaneCount(_ loaded: EditRecords.Loaded) -> String {
        Format.count(loaded.records.count, "recorded change") + (loaded.beyondLimit ? " (the last \(EditRecords.limit))" : "")
    }

    static func editsPaneEmpty(_ loaded: EditRecords.Loaded) -> String {
        loaded.unreadable ? "The transcript could not be read, or no longer holds these records. The counts in Details come from the index."
                          : "The transcript no longer holds a record of a change to this file. The counts in Details come from the index."
    }

    /// "Edit · +3 / −1", "Write · created · +120", "Edit · failed" — the call, and what the index counted for it.
    static func editRecordTitle(_ r: EditRecord) -> String {
        ([r.tool, kind(r.tally)] + [lines(r.tally)].compactMap { $0 }).joined(separator: " · ")
    }

    /// What the record's own text is, by the tool that wrote it.
    static func editBeforeLabel(_ r: EditRecord) -> String {
        r.tally.deletes > 0 ? "The file it deleted held:" : "It replaced:"
    }
    static func editAfterLabel(_ r: EditRecord) -> String {
        if r.tool == "apply_patch" { return r.tally.creates > 0 ? "It wrote:" : "Its patch, as recorded:" }
        return r.tool == "Write" || r.tally.creates > 0 ? "It wrote:" : "with:"
    }
    static let editCut = "Shortened here; the transcript holds the rest."

    /// What the record's own fields say beyond the agent's words: Codex's status for the patch, and where a moved
    /// file came from. Herdway's sentence about the record — printed plain, never inside the agent's quotation marks.
    static func editRecordFields(_ r: EditRecord, agent: AgentKind) -> String? {
        var parts: [String] = []
        if let status = r.status { parts.append("\(agent.displayName) recorded the patch as \(status)") }
        if let from = r.movedFrom { parts.append("moved from \(from)") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ") + "."
    }

    static func editRecordSpoken(_ r: EditRecord, agent: AgentKind, isRun: Bool) -> String {
        var parts = [(isRun ? "A spawned run's " : "") + editRecordTitle(r)]
        if let before = r.before { parts.append(editBeforeLabel(r) + " " + before) }
        if let after = r.after { parts.append(editAfterLabel(r) + " " + after) }
        if let fields = editRecordFields(r, agent: agent) { parts.append(fields) }
        if let said = r.said { parts.append(RecordCopy.agentWords(said, agent: agent)) }
        if r.cut { parts.append(editCut) }
        parts.append(r.at.map(Format.date) ?? "This record carries no time.")
        return parts.joined(separator: ", ")
    }

    /// The block's ⓘ.
    static let changedNote = "What the agent recorded asking its edit tools to do, and what git says about each file now, each with its time. A command that wrote a file is not in this list (see Commands worth a look); whether a change is the agent's or yours, git cannot say."

    // MARK: Projects

    /// "Last 30 days: agents changed 212 files in 41 sessions · 3 still uncommitted as of 10:42 AM" — nil when nothing was changed.
    static func projectLine(_ f: ProjectEditFacts, now: Date = Date()) -> String? {
        guard f.files > 0 || f.incompleteSessions > 0 else { return nil }
        if f.files == 0 { return "Last \(EditFacts.days) days: file changes could not be fully read or located in \(Format.count(f.incompleteSessions, "session"))" }
        var s = "Last \(EditFacts.days) days: agents changed " + (f.incompleteSessions > 0 ? "at least " : "")
            + "\(Format.count(f.files, "file")) in \(Format.count(f.sessions, "session"))"
        // What git did not answer about is said beside what it did: "none uncommitted" is about every file counted.
        let unasked = f.notCheckedFiles > 0 ? " · \(f.notCheckedFiles.formatted()) not checked in git" : ""
        if f.uncommittedFiles > 0 {
            s += " · \(f.uncommittedFiles.formatted()) still uncommitted" + (f.checkedAt.map { " " + asOf($0, now: now) } ?? "") + unasked
        } else if let why = f.notChecked {
            s += " · " + reason(why)
        } else if f.notCheckedFiles > 0 {
            s += unasked
        } else if let at = f.checkedAt, f.incompleteSessions == 0 {
            s += " · none uncommitted " + asOf(at, now: now)
        }
        if f.incompleteSessions > 0 { s += " · file records incomplete in \(Format.count(f.incompleteSessions, "session"))" }
        return s
    }

    /// The line's ⓘ: its two sources, and the files changed most.
    static func projectHelp(_ f: ProjectEditFacts, project: String) -> String {
        var s = "From the agents' own edit records (\(agentsRead)), and git status in the checkouts those files are in. Uncommitted is git's word for a file that is modified or untracked now; git cannot say whose change it is."
        if !f.topFiles.isEmpty {
            s += " Changed most: " + zip(f.topFiles, f.topCounts).map { "\(displayPath($0, project: project)) (\(Format.count($1, "session")))" }.joined(separator: ", ") + "."
        }
        return s
    }

    // MARK: The Doctor's card

    /// How the card says the last turn ended. The agent's own sentence is in the session; this is its kind.
    static func stoppedPhrase(_ e: TurnEnding, agent: AgentKind) -> String {
        let name = agent.displayName
        switch e.kind {
        case .limit:
            switch e.window {
            case .session: return "\(name) stopped on its session limit"
            case .weekly: return "\(name) stopped on its weekly limit"
            case .opus, .sonnet, .fable: return "\(name) stopped on its \(e.window!.label)"
            case .credits: return "\(name) stopped on usage credits"
            case .spend: return "\(name) stopped on a spend limit"
            case .allowance: return "\(name) stopped on your organisation's allowance"
            case .usage: return "\(name) stopped on a usage limit"
            case nil: return "\(name) stopped on a rate limit"
            }
        case .finished: return "\(name) finished its last turn"
        case .overloaded: return "\(name) stopped on an overloaded service"
        case .lostConnection: return "\(name) stopped when its reply did not arrive whole"
        case .couldNotConnect: return "\(name) stopped when it could not connect"
        case .error: return "\(name) stopped on an error"
        case .aborted: return "\(name) ended its turn early"
        case .stoppedByYou: return "You stopped \(name)"
        }
    }

    /// "Codex stopped on a usage limit with 4 changed files still uncommitted (atlas-web)".
    static func stoppedTitle(_ s: StoppedWithEdits) -> String {
        let project = Format.projectName(s.project).map { " (\($0))" } ?? ""
        return "\(stoppedPhrase(s.ending, agent: s.agent)) with \(Format.count(s.files.count, "changed file")) still uncommitted\(project)"
    }

    /// When it ended, the files (up to five), where git was asked and when, and that Herdway changes nothing in git.
    static func stoppedDetail(_ s: StoppedWithEdits, now: Date = Date()) -> String {
        var out = RecordCopy.endingTitle(s.ending, agent: s.agent)
        let details = RecordCopy.endingDetails(s.ending, now: now)
        if !details.isEmpty { out += " · " + details.joined(separator: " · ") }
        out += ". Still modified or untracked: " + s.files.prefix(5).map { displayPath($0, project: s.project) }.joined(separator: ", ")
        if s.files.count > 5 { out += ", +\(s.files.count - 5) more" }
        out += " — " + (s.checkedAt.map { asOf($0, now: now) + ", " } ?? "") + "from git status"
            + (s.checkout.map { " in \(FS.abbreviate($0))" } ?? "") + "."
        out += " Git's word for the tree now: it does not say whose change a file is. Herdway changes nothing in git."
        return out
    }

    // MARK: The chips

    static let changedChipHelp = "Sessions where the agent's edit tools changed at least one file, as the agent recorded it."
    static let uncommittedChipHelp = "Sessions where a file the agent changed is still modified or untracked in its git checkout, as of the last check. Git's word, not a judgement."

    // MARK: The diagnostic report

    /// "Claude Code 1,846 in 105 sessions · Codex 5,209 in 254 sessions · outside the project 148" — counts only.
    static func reportChanged(_ f: EditFacts) -> String {
        let agents = AgentKind.allCases.filter { (f.reportSessions[$0] ?? 0) > 0 }
        let incomplete = f.reportIncompleteSessions > 0 ? "file records incomplete in \(Format.count(f.reportIncompleteSessions, "session"))" : nil
        guard !agents.isEmpty else { return incomplete ?? "none in \(agentsRead) records" }
        return (agents.map { "\($0.displayName) \((f.reportFiles[$0] ?? 0).formatted())\(incomplete == nil ? "" : " located") in \(Format.count(f.reportSessions[$0] ?? 0, "session"))" }
                + ["outside the project \(f.reportOutsideProject.formatted())"] + [incomplete].compactMap { $0 }).joined(separator: " · ")
    }

    /// "7 sessions · 89 files (as of 10:42 AM)", or why git was not asked.
    static func reportUncommitted(_ f: EditFacts, now: Date = Date()) -> String {
        if let why = f.unavailable { return reason(why) }
        guard let at = f.checkedAt else { return "git not asked yet" }
        // Nothing to ask about is not "none uncommitted": no session in the window changed a file.
        guard !f.states.isEmpty else { return "no session changed a file in the last \(EditFacts.days) days, so git was asked nothing" }
        return "\(Format.count(f.uncommittedSessions, "session")) · \(Format.count(f.uncommittedFiles, "file")) (\(asOf(at, now: now)), last \(EditFacts.days) days)"
            + (f.notCheckedSessions > 0 ? " · \(Format.count(f.notCheckedSessions, "session")) not checked in git" : "")
    }

    // MARK: The scan

    /// What the git phase says it found: "git status in 12 checkouts", with what it kept from before.
    static func phaseDetail(asked: Int, kept: Int, uncommitted: Int) -> String {
        var s = asked + kept == 0 ? "no checkout to ask" : "git status in \(Format.count(asked, "checkout"))"
        if kept > 0 { s += asked == 0 ? " · \(Format.count(kept, "checkout")) asked under 5 minutes ago" : " · \(kept.formatted()) asked under 5 minutes ago" }
        if asked + kept > 0 { s += " · \(Format.count(uncommitted, "session")) with edits uncommitted" }
        return s
    }

    /// What Herdway runs, said wherever it lists what it runs (Settings, the welcome, Help).
    static let settingsToggle = "Check git for files agents changed"
    static let settingsCaption = "Herdway runs `git status`, `git ls-files` and `git log`, read-only, in the checkouts your agents worked in, after each scan. It never writes to git."
    static let runsSentence = "It asks git — status, ls-files and log, read-only — about the files your agents changed, in the checkouts they worked in; Settings ▸ General ▸ Check git for files agents changed turns that off."
}
