import AppKit
import SwiftUI
import Testing
@testable import Herdway

// HANDOFF_PLAN T98, T99, T101: the words every new surface prints, held to this cycle's rules; the facts built from
// the records and git's answers together; the Doctor's card and when it comes back; the handoff note; the two reads of
// a transcript's end; a file's changes read back for Show in conversation; and the renders.

/// Records and git answers for these suites: one Claude Code session that changed five files and stopped on its weekly
/// limit, with a file in each of the states a person meets.
enum HandoffFixtures {
    static let project = "/code/atlas-web"
    static let now = Date(timeIntervalSince1970: 1_791_000_000)   // 2026-10-03

    static func tally(edits: Int = 0, creates: Int = 0, deletes: Int = 0, added: Int = 0, removed: Int = 0, created: Int = 0, failed: Int = 0,
                      place: EditPlace = .insideProject, at: Date? = HandoffFixtures.now.addingTimeInterval(-7_200), line: Int? = 40) -> FileEditTally {
        var t = FileEditTally()
        t.edits = edits; t.creates = creates; t.deletes = deletes; t.linesAdded = added; t.linesRemoved = removed; t.createdLines = created
        t.failed = failed; t.place = place; t.lastAt = at; t.lastLine = line
        t.changedAt = t.wasChanged ? at : nil
        return t
    }

    static let files: [String: FileEditTally] = [
        "\(project)/Sources/Index.swift": tally(edits: 3, added: 41, removed: 12),
        "\(project)/docs/plan.md": tally(creates: 1, created: 120),
        "\(project)/Sources/New.swift": tally(edits: 2, creates: 1, added: 9, removed: 1, created: 30),
        "\(project)/build/report.html": tally(creates: 1, created: 300),
        "\(project)/Sources/Refused.swift": tally(failed: 2),
    ]

    static func session(_ id: String = "s1", agent: AgentKind = .claude, now: Date = HandoffFixtures.now, files: [String: FileEditTally]? = HandoffFixtures.files,
                        ending: TurnEnding.Kind? = .limit, endedAgo: TimeInterval = 7_000, project: String = HandoffFixtures.project) -> SessionRecord {
        var s = ActivityFixtures.record(id, agent: agent, at: now.addingTimeInterval(-endedAgo - 1_800), minutes: 30, project: project,
                                        resume: agent == .claude ? "claude --resume \(id)" : "codex resume \(id)")
        s.cliVersion = agent == .claude ? "2.1.294" : "0.160.1"
        s.gitBranch = "feature/csv-export"
        s.firstPrompt = "Add a CSV export to the reports page"
        s.fileEdits = files
        s.endings = ending.map { [TurnEnding(kind: $0, code: $0 == .limit ? "rate_limit" : nil, sentence: $0 == .limit ? .weeklyLimit : nil,
                                             window: $0 == .limit ? .weekly : nil, resetText: $0 == .limit ? "3am (America/New_York)" : nil,
                                             resetsAt: $0 == .limit ? now.addingTimeInterval(9 * 3600) : nil, at: now.addingTimeInterval(-endedAgo), record: 131)] } ?? []
        s.lastReplyLine = 120
        s.commandCounts = [:]
        s.commandNotes = []
        return s
    }

    enum State { case modified, untracked, committed, clean, ignored, gone, folderGone, outside, deleted }

    /// A snapshot in which each path reads as the state given, checked at `at`.
    static func snapshot(_ states: [String: State], root: String = HandoffFixtures.project, at: Date = HandoffFixtures.now.addingTimeInterval(-300),
                         edited: Date = HandoffFixtures.now.addingTimeInterval(-7_200)) -> GitSnapshot {
        var snapshot = GitSnapshot(checkedAt: at)
        var checkout = GitCheckout(root: root, checkedAt: at, logSince: edited.addingTimeInterval(-86_400))
        checkout.logRead = true
        for (path, state) in states {
            let relative = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
            func place(exists: Bool = true, folder: Bool = true) {
                snapshot.locations[path] = Located(location: .checkout(root: root, relative: relative, exists: exists, folderExists: folder), at: at)
            }
            switch state {
            case .modified: place(); checkout.status[relative] = " M"
            case .untracked: place(); checkout.status[relative] = "??"
            case .deleted: place(exists: false); checkout.status[relative] = " D"
            case .committed: place(); checkout.asked.insert(relative); checkout.tracked.insert(relative); checkout.lastCommit[relative] = edited.addingTimeInterval(600)
            case .clean: place(); checkout.asked.insert(relative); checkout.tracked.insert(relative)
            case .ignored: place(); checkout.asked.insert(relative)
            case .gone: snapshot.locations[path] = Located(location: .gone(folderExists: true), at: at)
            case .folderGone: snapshot.locations[path] = Located(location: .gone(folderExists: false), at: at)
            case .outside: snapshot.locations[path] = Located(location: .outsideCheckout, at: at)
            }
        }
        snapshot.checkouts[root] = checkout
        return snapshot
    }

    static let git = snapshot(["\(project)/Sources/Index.swift": .modified, "\(project)/docs/plan.md": .committed,
                               "\(project)/Sources/New.swift": .untracked, "\(project)/build/report.html": .ignored])

    static func changed(_ session: SessionRecord) -> [ChangedFile] { EditRollup.files(of: session, members: [session]) ?? [] }
}

/// Preferences held in memory only. A test that flips a switch must not leave a plist in the preferences of the
/// person running the suite, which a `UserDefaults` suite that is written to does.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var held: [String: Any] = [:]
    override func data(forKey defaultName: String) -> Data? { lock.lock(); defer { lock.unlock() }; return held[defaultName] as? Data }
    override func set(_ value: Any?, forKey defaultName: String) { lock.lock(); held[defaultName] = value; lock.unlock() }
}

// MARK: - The words

@Suite struct HandoffCopyTests {
    private let project = HandoffFixtures.project
    private let now = HandoffFixtures.now
    private var calendar: Calendar { ActivityFixtures.eastern() }

    @Test func gitsWordForEveryState() {
        let states: [(GitFileState, String)] = [
            (.committedSince, "committed since"), (.modified(deleted: false), "modified, uncommitted"), (.modified(deleted: true), "deleted, uncommitted"),
            (.untracked, "untracked"), (.ignored, "ignored by git"), (.cleanNoCommitSince, "clean, no later commit in this branch's history"),
            (.fileGone, "file gone"), (.folderGone, "folder gone"), (.outsideCheckout, "not in a git checkout"),
            (.temporary, "in a temporary folder"), (.agentHome, "in Claude Code's own folder, not in a checkout"),
            (.notChecked(.switchedOff), "git not checked: Settings ▸ General ▸ Check git for files agents changed is off"),
            (.notChecked(.gitMissing), "git not checked: git is not installed on this Mac"),
            (.notChecked(.notAsked), "git not asked yet"),
            (.notChecked(.folderAccess("Desktop")), "git not checked: macOS has not granted Herdway your Desktop folder"),
            (.notChecked(.notLocal), "git not checked: the checkout is not on this Mac's own disk"),
            (.notChecked(.volumeGone), "git not checked: the disk this file is on is not connected"),
            (.notChecked(.wholeHome), "git not checked: its checkout is your whole home folder, which Herdway does not walk"),
            (.notChecked(.guarded), "git not checked: outside the project, in a place macOS asks about before an app may read it"),
            (.notChecked(.failed("detected dubious ownership in repository at '/x'")), "git not checked: detected dubious ownership in repository at '/x'"),
            (.notChecked(.timedOut), "git not checked: git did not answer in time"),
            (.notChecked(.gitFolder), "inside the repository's own .git folder"),
            (.notChecked(.undated), "clean now; this record carries no time, so git cannot say whether a commit followed"),
        ]
        for (state, word) in states { #expect(HandoffCopy.word(state, agent: .claude) == word) }
        #expect(HandoffCopy.word(.agentHome, agent: .claude, memory: true) == "in Claude Code's memory folder, not in a checkout")
        #expect(HandoffCopy.word(.agentHome, agent: .codex) == "in Codex's own folder, not in a checkout")
        // The source and the time: git's where git answered, the time alone where the file system did, neither where nothing was read.
        let at = ActivityFixtures.at(calendar, 2026, 10, 3, 10, 42), later = ActivityFixtures.at(calendar, 2026, 10, 3, 11, 0)
        #expect(HandoffCopy.asOf(at, now: later, calendar: calendar).hasPrefix("as of 10:42"))
        #expect(!HandoffCopy.asOf(at, now: later.addingTimeInterval(2 * 86_400), calendar: calendar).hasPrefix("as of 10:42"), "another day's check says its day")
        let timed = HandoffCopy.wordWithTime(.modified(deleted: false), at: at, agent: .claude, now: later)
        #expect(timed.hasPrefix("modified, uncommitted (git, as of ") && timed.hasSuffix(")"))
        #expect(HandoffCopy.wordWithTime(.fileGone, at: at, agent: .claude, now: later).hasPrefix("file gone (as of "), "a file that is gone is not git's word")
        #expect(HandoffCopy.wordWithTime(.temporary, at: nil, agent: .claude, now: later) == "in a temporary folder")
    }

    @Test func aRowSaysThePathTheKindTheLinesAndGitsWord() {
        func file(_ path: String) -> ChangedFile { ChangedFile(path: path, tally: HandoffFixtures.files[path]!, sources: ["claude|s1"]) }
        let at = now.addingTimeInterval(-300)
        let edited = HandoffCopy.row(file("\(project)/Sources/Index.swift"), project: project, agent: .claude, git: (.modified(deleted: false), at), now: now)
        #expect(edited.hasPrefix("Sources/Index.swift · edited ×3 · +41 / −12 · modified, uncommitted (git, as of "))
        let created = HandoffCopy.row(file("\(project)/docs/plan.md"), project: project, agent: .claude, git: (.committedSince, at), now: now)
        #expect(created.hasPrefix("docs/plan.md · created · +120 · committed since (git, as of "))
        let both = HandoffCopy.row(file("\(project)/Sources/New.swift"), project: project, agent: .claude, git: (.untracked, at), now: now)
        #expect(both.hasPrefix("Sources/New.swift · created, edited ×2 · +39 / −1 · untracked (git, as of "))
        let failed = HandoffCopy.row(file("\(project)/Sources/Refused.swift"), project: project, agent: .claude, git: (.notChecked(.notAsked), nil), now: now)
        #expect(failed == "Sources/Refused.swift · 2 edits failed", "a refused call is a row that says failed, with no lines and no git word")
        // The kinds, one by one.
        #expect(HandoffCopy.kind(HandoffFixtures.tally(edits: 1)) == "edited" && HandoffCopy.kind(HandoffFixtures.tally(deletes: 1)) == "deleted")
        var moved = FileEditTally(); moved.moves = 1
        #expect(HandoffCopy.kind(moved) == "moved here")
        var held = FileEditTally(); held.held = 1
        #expect(HandoffCopy.kind(held) == "held for review, not written" && HandoffCopy.kind(HandoffFixtures.tally(failed: 1)) == "edit failed")
        // Lines: a file only created shows what was written; one whose lines the record does not hold says so.
        var unknown = HandoffFixtures.tally(edits: 1); unknown.linesKnown = false
        #expect(HandoffCopy.lines(unknown) == "lines not recorded")
        var partly = HandoffFixtures.tally(edits: 2, added: 4, removed: 1); partly.linesKnown = false
        #expect(HandoffCopy.lines(partly) == "+4 / −1 (some not recorded)")
        #expect(HandoffCopy.lines(HandoffFixtures.tally(deletes: 1, removed: 30)) == "−30" && HandoffCopy.lines(HandoffFixtures.tally(edits: 1, added: 2)) == "+2")
        #expect(HandoffCopy.lines(HandoffFixtures.tally(failed: 1)) == nil)
        // A path outside the project is printed from the home folder; a sibling folder is not "inside".
        #expect(HandoffCopy.displayPath("/code/atlas-web-old/a.txt", project: project) == "/code/atlas-web-old/a.txt")
        #expect(HandoffCopy.displayPath("\(FS.home.path)/notes/a.md", project: project) == "~/notes/a.md")
        // Claude Code's notes, in its own sense.
        var noted = HandoffFixtures.tally(edits: 2, added: 3, failed: 1)
        noted.userModified = 1; noted.staleRecovered = 1; noted.contentNotInModelContext = 2
        #expect(HandoffCopy.notes(noted, agent: .claude) == ["you edited the proposed change before accepting it (Claude Code's note)",
                                                              "changed on disk since Claude Code read it (its note)", "1 edit failed"])
        #expect(HandoffCopy.rowHelp(noted, agent: .claude).contains("On 2 edits Claude Code recorded that the file's content was not in the model's context afterwards."))
        #expect(HandoffCopy.rowHelp(noted, agent: .claude).hasSuffix("A failed edit is one Claude Code recorded as an error or as declined."))
        #expect(!HandoffCopy.rowHelp(HandoffFixtures.tally(edits: 1), agent: .claude).contains("failed"))
        // VoiceOver: path, kind, lines, git's word, its time — in that order.
        let spoken = HandoffCopy.rowSpoken(file("\(project)/Sources/Index.swift"), project: project, agent: .claude, git: (.modified(deleted: false), at), now: now)
        #expect(spoken.hasPrefix("Sources/Index.swift, edited ×3, plus 41, minus 12, modified, uncommitted, git, as of "), "\(spoken)")
    }

    @Test func theHeaderCountsFilesPatchLinesAndCreatesApart() {
        let s = HandoffFixtures.session()
        let header = HandoffCopy.changedHeader(HandoffFixtures.changed(s), agent: .claude)
        #expect(header == "Changed 4 files · +50 / −13 lines in Claude Code's patches · 3 created (+450 lines)", "\(header)")
        #expect(header.split(separator: " ").count <= 24, "the header's word budget")
        var own = s
        own.linesAdded = 980; own.linesRemoved = 260
        #expect(HandoffCopy.vendorLines(own) == "Claude Code's own session count: +980 / −260 lines (it counts a created file's every line).")
        #expect(HandoffCopy.vendorLines(s) == nil)
        var codex = own; codex.agent = .codex
        #expect(HandoffCopy.vendorLines(codex) == nil, "Codex writes no such count")
        // The agent's own folder, a deletion, lines the record does not hold.
        var memory = HandoffFixtures.tally(creates: 1, created: 14, place: .agentHome); memory.memory = 1
        var unknown = HandoffFixtures.tally(edits: 1); unknown.linesKnown = false
        let mixed = [ChangedFile(path: "/h/.claude/memory/n.md", tally: memory, sources: []), ChangedFile(path: "\(project)/a", tally: HandoffFixtures.tally(deletes: 1, removed: 9), sources: []),
                     ChangedFile(path: "\(project)/b", tally: unknown, sources: [])]
        #expect(HandoffCopy.changedHeader(mixed, agent: .claude)
                == "Changed 3 files · +0 / −9 lines in Claude Code's patches · 1 created (+14 lines) · 1 deleted · 1 in Claude Code's memory folder · lines not recorded for some")
        // Nothing changed, though calls were made.
        let failedOnly = [ChangedFile(path: "\(project)/a", tally: HandoffFixtures.tally(failed: 2), sources: [])]
        #expect(HandoffCopy.changedHeader(failedOnly, agent: .claude) == "No file changed: 2 edits failed")
        #expect(HandoffCopy.changedHeader(HandoffFixtures.changed(s), agent: .claude, beyondCap: 40).hasPrefix("Changed 44 files"))
        #expect(HandoffCopy.runsNote(spawnedFiles: 3, unreadRuns: 1) == "3 files of them by runs this session spawned · 1 spawned run not read for file changes.")
        #expect(HandoffCopy.runsNote(spawnedFiles: 0, unreadRuns: 0) == nil)
        #expect(HandoffCopy.moreRows(12) == "and 12 more")
    }

    @Test func aRecordNotReadSaysWhy() {
        var tail = HandoffFixtures.session(agent: .codex, files: nil)
        tail.transcriptFullyParsed = false
        #expect(HandoffCopy.notReadReason(tail).hasPrefix("File changes: not read in full"))
        let other = HandoffFixtures.session(agent: .opencode, files: nil)
        #expect(HandoffCopy.notReadReason(other).hasPrefix("Herdway reads file changes from Claude Code") && HandoffCopy.notReadReason(other).hasSuffix("only."))
        #expect(HandoffCopy.recordsNotRead(other).contains("no reader for OpenCode's turn endings"))
        // The two agents kept as database rows (T102): each says why its conversation was not read, and a read one
        // says its edit records are all Herdway reads of it.
        var encrypted = HandoffFixtures.session(agent: .antigravity, files: nil)
        encrypted.transcriptPath = "/Users/dev/.gemini/antigravity/conversations/c1.pb"
        #expect(HandoffCopy.notReadReason(encrypted) == "File changes: not read — Antigravity stores this conversation encrypted.")
        var columns = encrypted
        columns.transcriptPath = "/Users/dev/.gemini/antigravity/conversations/c1.db"
        #expect(HandoffCopy.notReadReason(columns) == "File changes: not read — this conversation's database holds no step records Herdway reads.")
        let composer = HandoffFixtures.session(agent: .cursor, files: nil)
        #expect(HandoffCopy.notReadReason(composer).hasPrefix("File changes: not read — Herdway could not read every message of this Cursor conversation"))
        #expect(HandoffCopy.filesCell(composer, inTree: false).text == "—", "not read is never an empty cell")
        let read = HandoffFixtures.session(agent: .cursor, files: [:])
        #expect(HandoffCopy.filesCell(read, inTree: false).text == "" && read.editsAreRead && !read.recordsAreRead)
        #expect(HandoffCopy.recordsNotRead(read).hasPrefix("Herdway reads Cursor's file changes."))
        #expect(HandoffCopy.agentsRead == "Claude Code, Codex, Cursor and Antigravity")
        // A database row has no transcript line to open, and no note is written from it.
        #expect(!RecordFocus.canShowEdits(read) && !RecordFocus.canShowEdits(encrypted) && RecordFocus.canShowEdits(HandoffFixtures.session()))
        #expect(HandoffNote.available(read) != nil && HandoffNote.available(HandoffFixtures.session()) == nil)
        let cell = HandoffCopy.filesCell(HandoffFixtures.session(), inTree: false)
        #expect(cell.text == "4" && cell.spoken == "4 files changed" && cell.help?.contains("as Claude Code recorded it") == true)
        var parent = HandoffFixtures.session()
        parent.filesChangedInTree = 9; parent.childCount = 2
        #expect(HandoffCopy.filesCell(parent, inTree: true).text == "9" && HandoffCopy.filesCell(parent, inTree: true).help?.contains("and the runs it spawned") == true)
        #expect(HandoffCopy.filesCell(parent, inTree: false).text == "4")
    }

    @Test func theProjectLineAndTheReportLines() {
        var facts = ProjectEditFacts(files: 212, sessions: 41, topFiles: ["\(project)/a.swift"], topCounts: [7], uncommittedFiles: 3, uncommittedSessions: ["claude|s1"],
                                     checkedAt: now.addingTimeInterval(-60))
        #expect(HandoffCopy.projectLine(facts, now: now)?.hasPrefix("Last 30 days: agents changed 212 files in 41 sessions · 3 still uncommitted as of ") == true)
        #expect(HandoffCopy.projectHelp(facts, project: project).contains("Changed most: a.swift (7 sessions)."))
        facts.uncommittedFiles = 0
        #expect(HandoffCopy.projectLine(facts, now: now)?.contains("· none uncommitted as of ") == true)
        facts.checkedAt = nil; facts.notChecked = .switchedOff
        #expect(HandoffCopy.projectLine(facts, now: now)?.hasSuffix("· git not checked: Settings ▸ General ▸ Check git for files agents changed is off") == true)
        #expect(HandoffCopy.projectLine(ProjectEditFacts(), now: now) == nil, "a project nothing was changed in says nothing")
        var report = EditFacts()
        #expect(HandoffCopy.reportChanged(report).hasPrefix("none in "))
        #expect(HandoffCopy.reportUncommitted(report) == "git not asked yet")
        report.reportFiles = [.claude: 1_846, .codex: 5_209]; report.reportSessions = [.claude: 105, .codex: 254]; report.reportOutsideProject = 148
        #expect(HandoffCopy.reportChanged(report) == "Claude Code 1,846 in 105 sessions · Codex 5,209 in 254 sessions · outside the project 148")
        report.checkedAt = now.addingTimeInterval(-60)
        #expect(HandoffCopy.reportUncommitted(report, now: now) == "no session changed a file in the last 30 days, so git was asked nothing")
        report.states = ["claude|s1": .someUncommitted(2)]; report.uncommittedSessions = 7; report.uncommittedFiles = 89
        #expect(HandoffCopy.reportUncommitted(report, now: now).hasPrefix("7 sessions · 89 files (as of "))
        report.unavailable = .gitMissing
        #expect(HandoffCopy.reportUncommitted(report, now: now) == "git not checked: git is not installed on this Mac")
        #expect(HandoffCopy.phaseDetail(asked: 12, kept: 0, uncommitted: 3) == "git status in 12 checkouts · 3 sessions with edits uncommitted")
        #expect(HandoffCopy.phaseDetail(asked: 1, kept: 21, uncommitted: 0) == "git status in 1 checkout · 21 asked under 5 minutes ago · 0 sessions with edits uncommitted")
        #expect(HandoffCopy.phaseDetail(asked: 0, kept: 0, uncommitted: 0) == "no checkout to ask")
    }

    /// HANDOFF_PLAN §3 rule 1: no sentence joins the agent's record and git's word into a cause. The words broke,
    /// damaged, corrupted, forgot, lost and safe — and "left behind", which the plan keeps to itself — appear nowhere.
    @Test func noSentenceNamesACause() {
        let s = HandoffFixtures.session()
        var sentences: [String] = [HandoffCopy.changedNote, HandoffCopy.changedChipHelp, HandoffCopy.uncommittedChipHelp, HandoffCopy.settingsToggle,
                                   HandoffCopy.settingsCaption, HandoffCopy.runsSentence, HandoffCopy.editCut, WelcomeCopy.git]
        let whys: [GitNotChecked] = [.switchedOff, .gitMissing, .notAsked, .folderAccess("Documents"), .guarded, .notLocal, .volumeGone, .wholeHome,
                                     .failed("bad revision"), .failed("an object git needs is not on this Mac (a partial clone holds only some), and Herdway fetches nothing"), .timedOut, .gitFolder, .undated]
        let states: [GitFileState] = [.committedSince, .modified(deleted: false), .modified(deleted: true), .untracked, .ignored, .cleanNoCommitSince, .fileGone,
                                      .folderGone, .outsideCheckout, .agentHome, .temporary] + whys.map { .notChecked($0) }
        for agent in [AgentKind.claude, .codex, .cursor, .antigravity] {
            for state in states {
                sentences.append(HandoffCopy.wordWithTime(state, at: now, agent: agent, memory: true, now: now))
                for file in HandoffFixtures.changed(s) {
                    sentences.append(HandoffCopy.row(file, project: project, agent: agent, git: (state, now), now: now))
                    sentences.append(HandoffCopy.rowSpoken(file, project: project, agent: agent, git: (state, now), now: now))
                    sentences.append(HandoffCopy.rowHelp(file.tally, agent: agent))
                }
            }
            sentences.append(HandoffCopy.changedHeader(HandoffFixtures.changed(s), agent: agent))
            var noted = HandoffFixtures.tally(edits: 1, failed: 1); noted.userModified = 1; noted.staleRecovered = 1; noted.held = 1
            sentences += HandoffCopy.notes(noted, agent: agent)
            for kind in TurnEnding.Kind.allCases {
                for window in TurnEnding.Window.allCases.map(Optional.some) + [nil] {
                    let stopped = StoppedWithEdits(session: s.id, agent: agent, sessionId: "s1", project: project,
                                                   ending: TurnEnding(kind: kind, window: window, at: now, record: 1), files: Array(HandoffFixtures.files.keys),
                                                   checkout: project, checkedAt: now, resumeLine: nil)
                    sentences += [HandoffCopy.stoppedTitle(stopped), HandoffCopy.stoppedDetail(stopped, now: now)]
                }
            }
        }
        // This cycle's two chips. The record plan's *Ended on an error* names "a lost connection", the agent's own kind of
        // ending since that plan; it is not a sentence about a file.
        for chip in [SessionChip.changedFiles, .editsUncommitted] { sentences += [chip.title, chip.shortTitle, chip.help] }
        sentences += [HandoffCopy.notReadReason(s), HandoffCopy.recordsNotRead(HandoffFixtures.session(agent: .cursor, files: nil))]
        sentences += [HandoffCopy.projectLine(ProjectEditFacts(files: 2, sessions: 1, uncommittedFiles: 1, checkedAt: now), now: now) ?? "",
                      HandoffCopy.projectHelp(ProjectEditFacts(files: 2, sessions: 1), project: project), HandoffNote.header(now: now), HandoffNote.help(s),
                      HandoffNote.copiedNotice(characters: 3_120), HandoffNote.copiedAnnouncement, HandoffNote.available(HandoffFixtures.session(agent: .cursor)) ?? ""]
        // A lost connection is the agent's own kind of ending, filed under that word since the record plan; no other
        // "lost" is said, and the card words that ending another way.
        let banned = ["broke", "damag", "corrupt", "forgot", "forget", " lost", "lost ", "safe", "left behind", "abandon", "the agent left", "blame", "fault"]
        for sentence in sentences {
            let lower = sentence.lowercased()
            for word in banned { #expect(!lower.contains(word), "“\(word)” in: \(sentence)") }
        }
        #expect(sentences.count > 500)
    }
}

// MARK: - The facts

@Suite struct EditFactsTests {
    private let now = HandoffFixtures.now
    private let project = HandoffFixtures.project

    @Test func aSessionsStateTheChipTheProjectAndTheCard() {
        let stopped = HandoffFixtures.session("s1")
        // A second session in the same project that finished, with everything committed; a third that the person
        // stopped with one file untracked; an old one outside the 30 days; one that changed nothing.
        var finished = HandoffFixtures.session("s2", files: ["\(project)/docs/plan.md": HandoffFixtures.tally(edits: 1, added: 2)], ending: nil)
        finished.endings = []
        let person = HandoffFixtures.session("s3", files: ["\(project)/Sources/New.swift": HandoffFixtures.tally(edits: 1, added: 1)], ending: .stoppedByYou, endedAgo: 3_600)
        let old = HandoffFixtures.session("s4", files: ["\(project)/Sources/Index.swift": HandoffFixtures.tally(edits: 1)], ending: .limit, endedAgo: 40 * 86_400)
        let idle = HandoffFixtures.session("s5", files: [:], ending: .limit)
        var run = HandoffFixtures.session("s1:agent-1", files: ["\(project)/Sources/Run.swift": HandoffFixtures.tally(edits: 1, added: 3)], ending: nil)
        run.parentSessionId = "s1"; run.isSubagent = true
        var git = HandoffFixtures.git
        git.locations["\(project)/Sources/Run.swift"] = Located(location: .checkout(root: project, relative: "Sources/Run.swift", exists: true, folderExists: true), at: now)
        git.checkouts[project]?.status["Sources/Run.swift"] = " M"
        let facts = EditFacts.build([stopped, finished, person, old, idle, run], git: git, now: now)

        #expect(facts.states["claude|s1"] == .someUncommitted(3), "Index.swift modified, New.swift untracked, and the run's Run.swift")
        #expect(facts.states["claude|s2"] == .everyCommitted)
        #expect(facts.states["claude|s3"] == .someUncommitted(1))
        #expect(facts.states["claude|s4"] == nil, "outside the scan's 30 days: asked when its session is opened")
        #expect(facts.states["claude|s5"] == nil, "a session that changed nothing has no state")
        #expect(facts.uncommitted == ["claude|s1", "claude|s1:agent-1", "claude|s3"], "the sessions, and the runs under them")
        #expect(facts.uncommittedSessions == 2 && facts.uncommittedFiles == 3, "each file once, however many sessions changed it")
        let p = facts.projects[project]
        // Index, plan, New and report from the first session, Run from its run; the other two sessions changed files already counted.
        #expect(p?.files == 5 && p?.sessions == 3 && p?.uncommittedFiles == 3, "\(String(describing: p))")
        #expect(p?.uncommittedSessions == ["claude|s3", "claude|s1"], "newest first")
        #expect(p?.topFiles.first == "\(project)/Sources/New.swift" || p?.topFiles.first == "\(project)/docs/plan.md", "the files most sessions changed")
        #expect(p?.checkedAt != nil && p?.notChecked == nil)
        // The card: a session whose last turn stopped early, within seven days — the person's own stop too, never a finished one.
        #expect(facts.stopped.map(\.session) == ["claude|s3", "claude|s1"])
        let card = facts.stopped.first { $0.session == "claude|s1" }
        #expect(card?.files.first == "\(project)/Sources/Index.swift" && card?.files.count == 3 && card?.checkout == project)
        #expect(card?.resumeLine == "cd /code/atlas-web && claude --resume s1")
        // The report: 60 days, so the old session counts there.
        #expect(facts.reportSessions[.claude] == 4 && facts.reportFiles[.claude] == 5 && facts.reportOutsideProject == 0)
        // "Outside the project" counts what an agent changed elsewhere on the Mac — not the files in its own folder,
        // its memory and its plans, which are where it is meant to write.
        let wandering = HandoffFixtures.session("s6", files: ["/Users/dev/.claude/projects/x/memory/notes.md": HandoffFixtures.tally(creates: 1, created: 4, place: .agentHome),
                                                              "/Users/dev/.zshrc": HandoffFixtures.tally(edits: 1, added: 1, place: .home),
                                                              "/tmp/scratch/out.txt": HandoffFixtures.tally(creates: 1, created: 2, place: .temporary),
                                                              "/opt/tool/config.toml": HandoffFixtures.tally(edits: 1, place: .elsewhere)])
        #expect(EditFacts.build([wandering], git: git, now: now).reportOutsideProject == 3, "home, temporary and elsewhere; the agent's own folder apart")
        // A session git gave no answer about is counted beside the uncommitted ones, so a zero never reads as "none".
        let unasked = EditFacts.build([stopped], git: GitSnapshot(checkedAt: now), now: now)
        #expect(unasked.notCheckedSessions == 1 && unasked.uncommittedSessions == 0)
        #expect(HandoffCopy.reportUncommitted(unasked, now: now).hasSuffix("· 1 session not checked in git"), "\(HandoffCopy.reportUncommitted(unasked, now: now))")
        #expect(!HandoffCopy.reportUncommitted(facts, now: now).contains("not checked"))
        // The project's line says "none uncommitted" only when git answered about every file it counts.
        let partly = EditFacts.build([stopped], git: HandoffFixtures.snapshot(["\(project)/docs/plan.md": .committed]), now: now).projects[project]
        #expect(partly?.notCheckedFiles == 3 && partly?.uncommittedFiles == 0)
        #expect(partly.flatMap { HandoffCopy.projectLine($0, now: now) } == "Last 30 days: agents changed 4 files in 1 session · 3 not checked in git")
        let mixed = EditFacts.build([stopped], git: HandoffFixtures.snapshot(["\(project)/Sources/Index.swift": .modified]), now: now).projects[project]
        #expect(mixed.flatMap { HandoffCopy.projectLine($0, now: now) }?.hasSuffix("· 3 not checked in git") == true && mixed?.uncommittedFiles == 1)
    }

    @Test func aSessionResumedSinceItsLimitGetsNoCard() {
        var resumed = HandoffFixtures.session("s1")
        resumed.lastReplyLine = 200   // a reply after the ending at line 131
        let facts = EditFacts.build([resumed], git: HandoffFixtures.git, now: now)
        #expect(facts.states["claude|s1"] == .someUncommitted(2) && facts.stopped.isEmpty)
        let week = HandoffFixtures.session("s2", endedAgo: 8 * 86_400)
        #expect(EditFacts.build([week], git: HandoffFixtures.git, now: now).stopped.isEmpty, "the card looks seven days back")
    }

    @Test func gitNotAskedIsNeverNoneUncommitted() {
        let s = HandoffFixtures.session("s1")
        let off = EditFacts.build([s], git: GitSnapshot(unavailable: .switchedOff), now: now)
        #expect(off.states["claude|s1"] == .notChecked(.switchedOff) && off.uncommitted.isEmpty && off.stopped.isEmpty)
        #expect(off.projects[project]?.files == 4 && off.projects[project]?.notChecked == .switchedOff)
        #expect(HandoffCopy.projectLine(off.projects[project]!, now: now)?.contains("git not checked") == true)
        let never = EditFacts.build([s], git: GitSnapshot(), now: now)
        #expect(never.states["claude|s1"] == .notChecked(.notAsked))
        // One file answered as committed, one not asked: the session is not called committed.
        let partial = HandoffFixtures.snapshot(["\(project)/docs/plan.md": .committed])
        #expect(EditFacts.build([s], git: partial, now: now).states["claude|s1"] == .notChecked(.notAsked))
        // The askings a scan makes: sessions inside the window that changed something, each with its files.
        let askings = EditFacts.askings([s, HandoffFixtures.session("old", endedAgo: 40 * 86_400), HandoffFixtures.session("none", files: [:])],
                                        roots: [:], now: now)
        #expect(askings.map(\.session) == ["claude|s1"] && askings.first?.files.count == 5)
    }
}

// MARK: - The Doctor's card

@Suite struct UncommittedEditsCardTests {
    private let now = HandoffFixtures.now
    private let project = HandoffFixtures.project
    private func stopped(_ kind: TurnEnding.Kind, files: [String] = ["/code/atlas-web/Sources/Index.swift", "/code/atlas-web/Sources/New.swift"], agent: AgentKind = .codex) -> StoppedWithEdits {
        StoppedWithEdits(session: "\(agent.rawValue)|s1", agent: agent, sessionId: "s1", project: project,
                         ending: TurnEnding(kind: kind, window: kind == .limit ? .usage : nil, at: now.addingTimeInterval(-3_600), record: 9),
                         files: files, checkout: project, checkedAt: now.addingTimeInterval(-120), resumeLine: "cd /code/atlas-web && codex resume s1")
    }

    @Test func theCardSaysHowItEndedAndWhatGitSaysAndTouchesNothing() {
        let finding = DoctorEngine.uncommittedEdits(stopped(.limit, files: (1...7).map { "/code/atlas-web/f\($0).swift" }), now: now)
        #expect(finding.id == "changes.uncommitted.codex.s1" && finding.severity == .medium && finding.agent == .codex)
        #expect(finding.title == "Codex stopped on a usage limit with 7 changed files still uncommitted (atlas-web)")
        #expect(finding.detail.contains("Still modified or untracked: f1.swift, f2.swift, f3.swift, f4.swift, f5.swift, +2 more"))
        #expect(finding.detail.contains("from git status in /code/atlas-web.") && finding.detail.hasSuffix("Herdway changes nothing in git."))
        #expect(finding.detail.contains("it does not say whose change a file is"))
        #expect(finding.fixes.map(\.label) == ["Open the session", "Reveal in Finder", "Copy the resume line", "Copy a handoff note"])
        #expect(finding.fixes.allSatisfy { !$0.kind.changesLocalState }, "the actions open, reveal and copy")
        #expect(finding.disposition == .review)
        #expect(DoctorTriage.nextUp([finding], reviews: [:]).map(\.id) == [finding.id], "a limit or an error reaches Next up")
        // The person's own stop is low; an error is medium.
        #expect(DoctorEngine.uncommittedEdits(stopped(.stoppedByYou), now: now).severity == .low)
        #expect(DoctorTriage.nextUp([DoctorEngine.uncommittedEdits(stopped(.stoppedByYou), now: now)], reviews: [:]).isEmpty)
        #expect(DoctorEngine.uncommittedEdits(stopped(.lostConnection, agent: .claude), now: now).severity == .medium)
        #expect(DoctorEngine.uncommittedEdits(stopped(.lostConnection, agent: .claude), now: now).title
                == "Claude Code stopped when its reply did not arrive whole with 2 changed files still uncommitted (atlas-web)")
        #expect(HandoffCopy.stoppedTitle(stopped(.stoppedByYou, files: ["/code/atlas-web/a"])) == "You stopped Codex with 1 changed file still uncommitted (atlas-web)")
    }

    @Test func aReviewedCardComesBackWhenAnotherFileIsUncommitted() {
        let two = DoctorEngine.uncommittedEdits(stopped(.limit), now: now)
        let review = FindingReview(two, at: now)
        #expect(FindingReviews.isReviewed(two, in: [two.id: review]))
        // Fewer files than were reviewed: still covered.
        let one = DoctorEngine.uncommittedEdits(stopped(.limit, files: ["/code/atlas-web/Sources/Index.swift"]), now: now)
        #expect(FindingReviews.isReviewed(one, in: [two.id: review]))
        // One more: news.
        let three = DoctorEngine.uncommittedEdits(stopped(.limit, files: ["/code/atlas-web/Sources/Index.swift", "/code/atlas-web/Sources/New.swift", "/code/atlas-web/c.swift"]), now: now)
        #expect(!FindingReviews.isReviewed(three, in: [two.id: review]))
        #expect(FindingReviews.reconciled([two.id: review], with: [three], unreadablePaths: [], incompleteAgents: []).isEmpty, "and its review is let go")
        #expect(FindingReviews.reconciled([two.id: review], with: [one], unreadablePaths: [], incompleteAgents: []).count == 1)
        // Any other finding is reviewed as it always was: by severity alone.
        let other = DoctorFinding(id: "context.big", severity: .low, category: .context, agent: nil, title: "t", detail: "d", evidence: [], paths: ["/a", "/b"], fixes: [])
        var grown = other; grown.paths = ["/a", "/b", "/c"]
        #expect(FindingReviews.isReviewed(grown, in: [other.id: FindingReview(other, at: now)]))
    }
}

// MARK: - The handoff note

@Suite(.sandboxedWrites) struct HandoffNoteTests {
    private let now = HandoffFixtures.now
    private let project = HandoffFixtures.project
    private func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
    private func stamp(_ minute: Int) -> String { String(format: "2026-10-03T14:%02d:00.000Z", minute) }

    private func inputs(_ s: SessionRecord, last: LastWords = LastWords(prompt: .init(text: "Now add the date range picker", at: HandoffFixtures.now.addingTimeInterval(-7_300)),
                                                                        reply: .init(text: "I added the picker and wired it to the query.", at: HandoffFixtures.now.addingTimeInterval(-7_100))),
                        git: GitSnapshot = HandoffFixtures.git, words: String? = "You've hit your weekly limit · resets 3am (America/New_York)") -> HandoffInputs {
        HandoffInputs(session: s, files: HandoffFixtures.changed(s), git: git, last: last, endingWords: words, now: now)
    }

    @Test func aNoteIsTheSessionsOwnWordsWithTheirSpeakersAndTimes() {
        var s = HandoffFixtures.session()
        s.commandCounts = ["recursiveDelete": 2, "gitPushForce": 1]
        var last = inputs(s).last
        last.recap = LiveRecap(text: "Added CSV export; the date picker is half done.", at: now.addingTimeInterval(-6_900))
        let note = HandoffNote.build(inputs(s, last: last))
        let blocks = note.components(separatedBy: "\n\n")
        #expect(blocks[0].hasPrefix("Handoff note · written by Herdway from this session's own records on ") && blocks[0].hasSuffix("· nothing below was generated."))
        #expect(blocks[1].hasPrefix("Session: Claude Code 2.1.294 · started ") && blocks[1].hasSuffix("· /code/atlas-web · branch feature/csv-export, as Claude Code recorded it"))
        #expect(blocks[2].hasPrefix("Ended: Claude Code hit your weekly limit · "))
        // "Ended" is the last turn's ending — the newest with no reply after it. A session that carried on past its
        // limit has endings in its record and no ended last turn, and its note says nothing of one.
        var carriedOn = s
        carriedOn.lastReplyLine = 200
        #expect(carriedOn.endings?.isEmpty == false && carriedOn.lastTurnEnding == nil)
        #expect(!HandoffNote.build(inputs(carriedOn, last: last)).contains("Ended: "))
        #expect(blocks[2].hasSuffix("\nClaude Code's words: “You've hit your weekly limit · resets 3am (America/New_York)”"))
        #expect(blocks[3].hasPrefix("First prompt (you, ") && blocks[3].hasSuffix(":\n    Add a CSV export to the reports page"))
        #expect(blocks[4].hasPrefix("Last prompt (you, ") && blocks[4].hasSuffix(":\n    Now add the date range picker"))
        #expect(blocks[5].hasPrefix("Last reply (Claude Code, ") && blocks[5].hasSuffix(":\n    I added the picker and wired it to the query."))
        #expect(blocks[6].hasPrefix("Claude Code's recap, ") && blocks[6].hasSuffix(":\n    Added CSV export; the date picker is half done."))
        let files = blocks[7].components(separatedBy: "\n")
        #expect(files[0] == "Files Claude Code's edit tools changed (4; a command that wrote a file is not listed):")
        #expect(files[1].hasPrefix("- build/report.html · created · +300 · ignored by git (git, as of "), "most lines first: \(files[1])")
        #expect(files.contains { $0.hasPrefix("- Sources/Index.swift · edited ×3 · +41 / −12 · modified, uncommitted (git, as of ") })
        #expect(files.count == 5 && !note.contains("Refused.swift"), "a file no call changed is not a changed file")
        #expect(blocks[8] == "Commands worth a look, as Claude Code recorded asking to run them: recursive delete 2 · git push --force 1")
        #expect(blocks[9] == "Resume in Claude Code: cd /code/atlas-web && claude --resume s1" && blocks.count == 10)
        #expect(note.count < HandoffNote.limit)
    }

    /// A reply with CRLF line ends: Swift reads "\r\n" as one character, so splitting on "\n" found no line in it and its
    /// heading and list sat at column 0, outside the quoted block (review, 2026-10-18).
    @Test func aQuotedBlockIndentsLinesThatEndInCRLF() {
        var quiet = HandoffFixtures.session("cx", agent: .codex, files: [:], ending: nil)
        quiet.endings = []
        let note = HandoffNote.build(HandoffInputs(session: quiet, files: [], last: LastWords(reply: .init(text: "Steps:\r\n# Build\r\n- run make", at: nil)), now: now))
        #expect(note.contains("    Steps:\n    # Build\n    - run make"), "\(note)")
        #expect(!note.contains("\n# Build") && !note.contains("\n- run make"))
    }

    @Test func emptySectionsAreLeftOutAndWhatWasNotReadIsSaid() {
        // A Codex thread that finished, changed nothing and ran nothing worth a look.
        var quiet = HandoffFixtures.session("cx", agent: .codex, files: [:], ending: nil)
        quiet.endings = []
        let note = HandoffNote.build(HandoffInputs(session: quiet, files: [], git: GitSnapshot(), last: LastWords(), now: now))
        #expect(note.components(separatedBy: "\n\n").count == 4, "header, session, first prompt, resume: \(note)")
        #expect(!note.contains("Ended:") && !note.contains("Files") && !note.contains("Commands") && !note.contains("Last reply"))
        #expect(note.hasSuffix("Resume in Codex: cd /code/atlas-web && codex resume cx"))
        // The same first and last prompt is said once.
        let same = HandoffNote.build(HandoffInputs(session: quiet, files: [], last: LastWords(prompt: .init(text: "Add a CSV export to the reports page", at: nil)), now: now))
        #expect(!same.contains("Last prompt"))
        // A reply further back than the walk goes, a transcript that cannot be read, a record not read for edits, git not asked.
        let far = HandoffNote.build(HandoffInputs(session: quiet, files: [], last: LastWords(replyNotRead: true), now: now))
        #expect(far.contains("Last reply: not read — it lies more than \(Format.bytes(Int64(LastWordsReader.noteWalkLimit))) before the end of the transcript."))
        #expect(Format.bytes(Int64(LastWordsReader.noteWalkLimit)) == "32 MB")
        #expect(HandoffNote.build(HandoffInputs(session: quiet, files: [], last: LastWords(unreadable: true), now: now)).contains("not read — the transcript could not be read."))
        var tail = quiet; tail.fileEdits = nil; tail.transcriptFullyParsed = false
        #expect(HandoffNote.build(HandoffInputs(session: tail, files: nil, now: now)).contains("Files changed: not read — File changes: not read in full"))
        let off = HandoffNote.build(inputs(HandoffFixtures.session(), git: GitSnapshot(unavailable: .switchedOff)))
        #expect(off.contains("is not listed; git not checked: Settings ▸ General ▸ Check git for files agents changed is off):"))
        #expect(off.contains("- Sources/Index.swift · edited ×3 · +41 / −12\n"), "no git word where git was not asked")
        // A live session's wait, in the agent's own word.
        var waiting = inputs(HandoffFixtures.session())
        waiting.waitingFor = "permission prompt"
        #expect(HandoffNote.build(waiting).contains("\n\nWaiting for you: permission prompt (Claude Code's own word, now)\n\n"))
        // The index's own cut of the first prompt is said, not passed off as the whole prompt.
        var long = quiet
        long.firstPrompt = String(repeating: "a", count: 300)
        #expect(HandoffNote.build(HandoffInputs(session: long, files: [], now: now)).contains("— its first 300 characters, as Herdway's index keeps it:"))
    }

    @Test func everyCutIsMarkedAndTheWholeStaysUnderItsLimit() {
        #expect(HandoffNote.cut("short", to: 10) == "short")
        #expect(HandoffNote.cut(String(repeating: "x", count: 700), to: 600) == String(repeating: "x", count: 600) + " … (100 more characters)")
        var s = HandoffFixtures.session()
        // Sixty files, a long reply, a long recap: more than a note holds.
        var many: [String: FileEditTally] = [:]
        for i in 0..<60 { many["\(project)/Sources/Feature\(i)/Component\(i)ViewController.swift"] = HandoffFixtures.tally(edits: 1, added: 100 - i, removed: i) }
        s.fileEdits = many
        var states: [String: HandoffFixtures.State] = [:]
        for path in many.keys { states[path] = .modified }
        var last = LastWords(prompt: .init(text: String(repeating: "prompt words ", count: 80), at: now), reply: .init(text: String(repeating: "reply words ", count: 300), at: now))
        last.recap = LiveRecap(text: String(repeating: "recap ", count: 200), at: now)
        let note = HandoffNote.build(HandoffInputs(session: s, files: HandoffFixtures.changed(s), git: HandoffFixtures.snapshot(states), last: last, now: now))
        #expect(note.count <= HandoffNote.limit, "\(note.count)")
        #expect(note.hasSuffix("Resume in Claude Code: cd /code/atlas-web && claude --resume s1"), "the resume line is never cut")
        #expect(note.contains("more characters)"), "a cut says how much it left out")
        let rows = note.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }
        #expect(rows.count >= HandoffNote.fileRowFloor + 1 && rows.count <= HandoffNote.fileRows + 1, "\(rows.count)")
        #expect(rows.last?.hasPrefix("- and ") == true && rows.last?.hasSuffix(" more") == true, "\(rows.last ?? "")")
        #expect(note.contains("Files Claude Code's edit tools changed (60;"), "the count is of every file, whatever rows are shown")
        // A first prompt of a length no trimming can absorb is cut with the rest, and the resume line still closes the note.
        var huge = s
        huge.projectPath = "/" + String(repeating: "p", count: 3_900)
        let hard = HandoffNote.build(HandoffInputs(session: huge, files: [], last: LastWords(), now: now))
        #expect(hard.count <= HandoffNote.limit + 4_000 && hard.contains("Resume in Claude Code: "))
    }

    /// Rule 3: outside its quotations, every line of a note is one of a fixed set of labels — Herdway writes no sentence of
    /// its own about the work.
    @Test func herdwayWritesNoSentenceOfItsOwn() {
        var s = HandoffFixtures.session()
        s.commandCounts = ["sudo": 1]
        var last = LastWords(prompt: .init(text: "second prompt", at: now), reply: .init(text: "a reply\nover two lines", at: now))
        last.recap = LiveRecap(text: "a recap", at: now)
        let note = HandoffNote.build(HandoffInputs(session: s, files: HandoffFixtures.changed(s), git: HandoffFixtures.git, last: last, endingWords: "the agent's sentence",
                                                   waitingFor: "input needed", now: now))
        let labels = ["Handoff note · written by Herdway", "Session: ", "Ended: ", "Claude Code's words: “", "Waiting for you: ", "First prompt (you", "Last prompt (you",
                      "Last reply (Claude Code", "Claude Code's recap", "Files Claude Code's edit tools changed (", "- ", "Commands worth a look, as Claude Code recorded asking to run them: ",
                      "Resume in Claude Code: "]
        for line in note.components(separatedBy: "\n") where !line.isEmpty && !line.hasPrefix("    ") {
            #expect(labels.contains { line.hasPrefix($0) }, "a line that is neither a label nor a quotation: \(line)")
        }
        for word in ["summary", "summar", "i think", "should", "recommend", "next step", "todo", "broke", "forgot", "safe", "switch to", "instead"] {
            #expect(!note.lowercased().contains(word), "“\(word)” in a note")
        }
        // Which sessions get one.
        #expect(HandoffNote.available(s) == nil)
        #expect(HandoffNote.available(HandoffFixtures.session(agent: .cursor)) == "Herdway writes a handoff note from Claude Code's and Codex's records only.")
        var row = s; row.transcriptPath = "db:claude:1"
        #expect(HandoffNote.available(row) == "This session has no transcript file to read its words from.")
    }

    // MARK: The two reads of a transcript's end

    private func claudeLines(tailPadding: Int = 0) -> [String] {
        func user(_ minute: Int, _ text: String, extra: [String: Any] = [:]) -> String {
            var r: [String: Any] = ["type": "user", "parentUuid": "p", "uuid": "u\(minute)", "sessionId": "s1", "cwd": project, "timestamp": stamp(minute),
                                    "message": ["role": "user", "content": text]]
            for (k, v) in extra { r[k] = v }
            return line(r)
        }
        func assistant(_ minute: Int, _ text: String, extra: [String: Any] = [:], model: String = "claude-opus-5") -> String {
            var r: [String: Any] = ["type": "assistant", "parentUuid": "p", "uuid": "a\(minute)", "requestId": "r\(minute)", "timestamp": stamp(minute),
                                    "message": ["model": model, "id": "m\(minute)", "usage": ["input_tokens": 10, "output_tokens": 5], "content": [["type": "text", "text": text]]]]
            for (k, v) in extra { r[k] = v }
            return line(r)
        }
        var out = [
            user(1, "FIRSTPROMPT add a CSV export"),
            assistant(2, "FIRSTREPLY on it"),
            user(3, "LASTPROMPT now the date picker"),
            assistant(4, "LASTREPLY the picker is in"),
            // What follows a reply and is neither a prompt nor a reply: a tool result, a slash command, Claude Code's own
            // error sentence, a reminder it wrote itself.
            line(["type": "user", "parentUuid": "p", "uuid": "t5", "timestamp": stamp(5), "toolUseResult": ["stdout": String(repeating: "o", count: tailPadding)],
                  "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "x", "content": "ok"]]]]),
            user(6, "<command-name>/cost</command-name>"),
            user(7, "META a skill body", extra: ["isMeta": true]),
            line(["type": "system", "subtype": "away_summary", "content": "RECAP half done (disable recaps in /config)", "timestamp": stamp(8)]),
            assistant(9, "You've hit your weekly limit · resets 3am", extra: ["isApiErrorMessage": true, "error": "rate_limit"], model: "<synthetic>"),
        ]
        out.append(line(["type": "cost-state", "totalCostUSD": 1.5]))
        return out
    }
    private func record(_ url: URL, agent: AgentKind = .claude) -> SessionRecord {
        var s = HandoffFixtures.session(agent: agent)
        s.transcriptPath = url.path
        return s
    }

    @Test func theLastPromptTheLastReplyAndTheRecapAreReadFromTheEnd() throws {
        let url = SaidFixtures.write(claudeLines(), "s1.jsonl", in: TestSandbox.tempDirectory("handoff-last"))
        let last = LastWordsReader.read(record(url))
        #expect(last.prompt?.text == "LASTPROMPT now the date picker" && last.prompt?.at == ClaudeTranscripts.date(stamp(3)))
        #expect(last.reply?.text == "LASTREPLY the picker is in", "Claude Code's own error sentence is the ending, not a reply")
        #expect(last.recap?.text == "RECAP half done", "the recap no prompt follows, without Claude Code's note about /config")
        #expect(!last.promptNotRead && !last.replyNotRead && !last.unreadable)
        // A reply that lies further back than the walk goes is said to be not read, never left out as if there were none.
        let padded = SaidFixtures.write(claudeLines(tailPadding: 200_000), "far.jsonl", in: TestSandbox.tempDirectory("handoff-far"))
        let short = LastWordsReader.read(record(padded), limit: 50_000)
        #expect(short.reply == nil && short.replyNotRead && short.prompt == nil && short.promptNotRead)
        #expect(short.recap?.text == "RECAP half done", "what the walk did reach is kept")
        #expect(LastWordsReader.read(record(padded)).reply?.text == "LASTREPLY the picker is in", "the default reach finds it")
        // A recap a prompt follows is of an earlier pause: the session went on, and it is not this session's recap.
        // The prompt is the transcript's last word here — no reply has come yet — so the walk goes on back past the
        // recap to find the last reply, and must not pick the recap up on the way.
        let resumedAfter = claudeLines().dropLast() + [
            line(["type": "user", "parentUuid": "p", "uuid": "u10", "sessionId": "s1", "cwd": project, "timestamp": stamp(10), "message": ["role": "user", "content": "AFTERRECAP carry on"]]),
        ]
        let later = LastWordsReader.read(record(SaidFixtures.write(Array(resumedAfter), "resumed.jsonl", in: TestSandbox.tempDirectory("handoff-resumed"))))
        #expect(later.prompt?.text == "AFTERRECAP carry on" && later.reply?.text == "LASTREPLY the picker is in")
        #expect(later.recap == nil, "the recap is of the pause before that prompt; the note would quote it as the session's last word on itself")
        // A file that is not there, and a database row.
        #expect(LastWordsReader.read(record(URL(fileURLWithPath: "/nonexistent/x.jsonl"))).unreadable)
        var row = record(url); row.transcriptPath = "db:claude:1"
        #expect(LastWordsReader.read(row).unreadable)
        // A branch's copied history is not this session's last word.
        let copied = line(["type": "assistant", "parentUuid": "p", "uuid": "c", "timestamp": stamp(0), "forkedFrom": ["sessionId": "src", "messageUuid": "m"],
                           "message": ["model": "claude-opus-5", "usage": ["input_tokens": 1], "content": [["type": "text", "text": "COPIED reply"]]]])
        let branch = SaidFixtures.write([copied], "branch.jsonl", in: TestSandbox.tempDirectory("handoff-branch"))
        #expect(LastWordsReader.read(record(branch)).reply == nil)
    }

    @Test func lastReplyUsesTheTopLevelErrorFlagRegardlessOfJSONSpacing() throws {
        let spaced = claudeLines().map { $0.replacingOccurrences(of: #""isApiErrorMessage":true"#, with: #""isApiErrorMessage" : true"#) }
        let root = TestSandbox.tempDirectory("handoff-error-flag")
        #expect(LastWordsReader.read(record(SaidFixtures.write(spaced, "spaced.jsonl", in: root))).reply?.text == "LASTREPLY the picker is in")

        let normalReply = line(["type": "assistant", "timestamp": stamp(10),
                                "metadata": ["isApiErrorMessage": true],
                                "message": ["role": "assistant", "content": "A real reply with nested diagnostic metadata"]])
        let nested = SaidFixtures.write(claudeLines() + [normalReply], "nested.jsonl", in: root)
        #expect(LastWordsReader.read(record(nested)).reply?.text == "A real reply with nested diagnostic metadata")
    }

    @Test func aHandoffByteLimitKeepsRecentWordsAndLabelsOnlyTheMissingOnes() throws {
        let reply = line(["type": "assistant", "message": ["role": "assistant", "content": "A recent reply"]])
        let root = TestSandbox.tempDirectory("handoff-byte-budget")
        let url = SaidFixtures.write([String(repeating: "x", count: 1 << 20), reply], "bounded.jsonl", in: root)
        let last = LastWordsReader.read(record(url), limit: reply.utf8.count + 2)
        #expect(last.reply?.text == "A recent reply")
        #expect(last.prompt == nil && last.promptNotRead)
        #expect(!last.replyNotRead && !last.unreadable)
        let zero = LastWordsReader.read(record(url), limit: 0)
        #expect(zero.promptNotRead && zero.replyNotRead && !zero.unreadable)
    }

    @Test func aCodexThreadsLastWords() throws {
        let lines = [
            #"{"timestamp":"2026-10-03T10:00:00.000Z","type":"session_meta","payload":{"id":"cx","cwd":"/code/atlas-web","timestamp":"2026-10-03T10:00:00.000Z"}}"#,
            #"{"timestamp":"2026-10-03T10:00:01.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","id":"u1","content":[{"type":"text","text":"FIRST do the export"}]}}}"#,
            #"{"timestamp":"2026-10-03T10:00:02.000Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"FIRSTREPLY ok"}]}}"#,
            #"{"timestamp":"2026-10-03T10:05:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>injected</environment_context>"}]}}"#,
            #"{"timestamp":"2026-10-03T10:05:01.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","id":"u2","content":[{"type":"text","text":"LAST now the picker"}]}}}"#,
            // What the client sends the model in the person's role after the prompt — context it put there itself —
            // is not what the person typed: where the rollout records the prompts as events, only those are prompts.
            #"{"timestamp":"2026-10-03T10:05:30.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"INJECTED by the client after the prompt"}]}}"#,
            #"{"timestamp":"2026-10-03T10:06:00.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","id":"a2","content":[{"type":"text","text":"LASTREPLY picker done"}]}}}"#,
            #"{"timestamp":"2026-10-03T10:06:01.000Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"LASTREPLY picker done"}]}}"#,
            #"{"timestamp":"2026-10-03T10:07:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t2","error":{"codex_error_info":"usage_limit_exceeded","message":"You’ve hit your usage limit."}}}"#,
        ]
        let url = SaidFixtures.write(lines, "rollout-cx.jsonl", in: TestSandbox.tempDirectory("handoff-codex"))
        let last = LastWordsReader.read(record(url, agent: .codex))
        #expect(last.prompt?.text == "LAST now the picker" && last.reply?.text == "LASTREPLY picker done" && last.recap == nil)
    }

    // MARK: Nothing is kept, and it goes through the pasteboard seam

    @MainActor @Test func copyingANoteWritesNothingAndSaysSo() async throws {
        let dir = TestSandbox.tempDirectory("handoff-copy")
        let url = SaidFixtures.write(claudeLines(), "s1.jsonl", in: dir)
        var s = record(url)
        s.firstPrompt = "FIRSTPROMPT add a CSV export"
        let finder = RecordingFinder()
        let model = AppModel()
        model.finder = finder
        model.sessions.sessions = [s]
        model.git = HandoffFixtures.git
        model.rebuildCoverage()
        let before = try FileManager.default.subpathsOfDirectory(atPath: TestSandbox.root.path).filter { !$0.hasPrefix("scratch/") }.sorted()
        let note = try #require(await model.copyHandoffNote(for: s))
        #expect(finder.copied == [note], "through the seam Copy Path uses, not over whatever the person last copied")
        #expect(note.contains("LASTPROMPT now the date picker") && note.contains("LASTREPLY the picker is in") && note.contains("RECAP half done"))
        #expect(note.contains("modified, uncommitted (git, as of "))
        #expect(model.actionNotice == HandoffNote.copiedNotice(characters: note.count) && model.actionNotice?.contains("Read it before you paste it") == true)
        // Nothing reached Herdway's own folder, and the session cache holds neither the last prompt nor the last reply.
        let after = try FileManager.default.subpathsOfDirectory(atPath: TestSandbox.root.path).filter { !$0.hasPrefix("scratch/") }.sorted()
        #expect(before == after, "a copy wrote \(Set(after).subtracting(before))")
        let cache = String(decoding: try #require(SessionIndexer.encodeCache(model.sessions)), as: UTF8.self)
        for kept in ["LASTPROMPT", "LASTREPLY", "RECAP half done"] { #expect(!cache.contains(kept), "\(kept) reached the session cache") }
        // Git's answers are in memory only: a cache would make "now" into "then".
        for word in ["checkedAt", "uncommitted", "\"status\"", "lastCommit", "\"tracked\""] { #expect(!cache.contains(word), "\(word) reached the session cache") }
        // No note for an agent whose records are not read for one.
        #expect(await model.copyHandoffNote(for: HandoffFixtures.session(agent: .cursor)) == nil && finder.copied.count == 1)
    }

    // MARK: A file's changes, read back

    @Test func showInConversationReadsEachChangeToOneFile() throws {
        let a = "\(project)/Sources/A.swift", b = "\(project)/b.txt"
        // As Claude Code writes a line: the solidus is not escaped, which is what the loader's byte test looks for.
        func line(_ object: [String: Any]) -> String {
            String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        }
        func call(_ minute: Int, _ id: String, _ tool: String, _ input: [String: Any]) -> String {
            line(["type": "assistant", "parentUuid": "p", "uuid": "a\(minute)", "requestId": "r\(minute)", "cwd": project, "timestamp": stamp(minute),
                  "message": ["model": "claude-opus-5", "id": "m\(minute)", "usage": ["input_tokens": 1, "output_tokens": 1],
                              "content": [["type": "tool_use", "id": id, "name": tool, "input": input]]]])
        }
        func result(_ minute: Int, _ id: String, _ tur: Any, error: Bool = false, text: String = "The file has been updated successfully.") -> String {
            var block: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": text]
            if error { block["is_error"] = true }
            return line(["type": "user", "parentUuid": "p", "uuid": "u\(minute)", "timestamp": stamp(minute), "toolUseResult": tur, "message": ["role": "user", "content": [block]]])
        }
        let lines = [
            call(1, "t1", "Edit", ["file_path": a, "old_string": "let x = 1", "new_string": "let x = 2"]),
            result(2, "t1", ["filePath": a, "oldString": "let x = 1", "newString": "let x = 2", "originalFile": "let x = 1\n",
                             "structuredPatch": [["lines": ["-let x = 1", "+let x = 2"]]], "userModified": false]),
            call(3, "t2", "Write", ["file_path": b, "content": "other file\n"]),
            result(4, "t2", ["type": "create", "filePath": b, "content": "other file\n", "structuredPatch": [], "originalFile": NSNull()]),
            call(5, "t3", "Edit", ["file_path": a, "old_string": "nope", "new_string": "y"]),
            result(6, "t3", "Error: String to replace not found in file.", error: true, text: "String to replace not found in file."),
        ]
        var s = HandoffFixtures.session()
        s.transcriptPath = SaidFixtures.write(lines, "edits.jsonl", in: TestSandbox.tempDirectory("handoff-edits")).path
        let loaded = EditRecords.load(path: a, sessions: [s])
        #expect(loaded.records.map(\.line) == [2, 6] && !loaded.unreadable)
        let first = try #require(loaded.records.first), second = try #require(loaded.records.last)
        #expect(first.tool == "Edit" && first.before == "let x = 1" && first.after == "let x = 2" && first.said == "The file has been updated successfully.")
        #expect(first.tally.edits == 1 && first.tally.linesAdded == 1 && first.tally.linesRemoved == 1 && first.at == ClaudeTranscripts.date(stamp(2)))
        #expect(second.tally.failed == 1 && second.before == nil && second.said == "String to replace not found in file.")
        #expect(HandoffCopy.editRecordTitle(first) == "Edit · edited · +1 / −1" && HandoffCopy.editRecordTitle(second) == "Edit · edit failed")
        #expect(EditRecords.load(path: b, sessions: [s]).records.map(\.after) == ["other file\n"])
        // One line answering two calls holds one record, and it is the call's whose file it names: the other call is
        // listed with no text of its own, never with its neighbour's.
        let pair = [
            line(["type": "assistant", "parentUuid": "p", "uuid": "a1", "requestId": "r1", "cwd": project, "timestamp": stamp(1),
                  "message": ["model": "claude-opus-5", "id": "m1", "usage": ["input_tokens": 1, "output_tokens": 1],
                              "content": [["type": "tool_use", "id": "pa", "name": "Edit", "input": ["file_path": a, "old_string": "x", "new_string": "y"]],
                                          ["type": "tool_use", "id": "pb", "name": "Edit", "input": ["file_path": b, "old_string": "x", "new_string": "y"]]]]]),
            line(["type": "user", "parentUuid": "p", "uuid": "u2", "timestamp": stamp(2),
                  "toolUseResult": ["filePath": b, "oldString": "NEIGHBOUR old", "newString": "NEIGHBOUR new", "originalFile": "x\n",
                                    "structuredPatch": [["lines": ["-x", "+y", "+z"]]], "userModified": false],
                  "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "pa", "content": "ok a"], ["type": "tool_result", "tool_use_id": "pb", "content": "ok b"]]]]),
        ]
        var two = s
        two.transcriptPath = SaidFixtures.write(pair, "pair.jsonl", in: TestSandbox.tempDirectory("handoff-edits-pair")).path
        let mine = try #require(EditRecords.load(path: a, sessions: [two]).records.first)
        #expect(mine.before == nil && mine.after == nil && mine.said == "ok a" && !mine.tally.linesKnown && mine.tally.linesAdded == 0, "\(mine)")
        let named = try #require(EditRecords.load(path: b, sessions: [two]).records.first)
        #expect(named.before == "NEIGHBOUR old" && named.after == "NEIGHBOUR new" && named.tally.linesAdded == 2 && named.said == "ok b")
        // Past the pane's limit it is the newest records that are listed.
        var many: [String] = []
        for i in 0..<(EditRecords.limit + 3) {
            many.append(call(i % 60, "m\(i)", "Write", ["file_path": b, "content": "v\(i)\n"]))
            many.append(result(i % 60, "m\(i)", ["type": "update", "filePath": b, "content": "v\(i)\n", "structuredPatch": [["lines": ["+v\(i)"]]], "originalFile": "x\n"]))
        }
        var busy = s
        busy.transcriptPath = SaidFixtures.write(many, "many.jsonl", in: TestSandbox.tempDirectory("handoff-edits-many")).path
        let capped = EditRecords.load(path: b, sessions: [busy])
        #expect(capped.beyondLimit && capped.records.count == EditRecords.limit && capped.records.last?.after == "v\(EditRecords.limit + 2)\n" && capped.records.first?.after == "v3\n")
        // A branch's copy of another session's records is that session's, and is not listed as this one's.
        let copiedIn = pair.map { $0.replacingOccurrences(of: "\"parentUuid\":\"p\"", with: "\"forkedFrom\":{\"messageUuid\":\"m\",\"sessionId\":\"src\"},\"parentUuid\":\"p\"") }
        var branch = s
        branch.transcriptPath = SaidFixtures.write(copiedIn, "copied.jsonl", in: TestSandbox.tempDirectory("handoff-edits-copied")).path
        #expect(EditRecords.load(path: b, sessions: [branch]).records.isEmpty)
        #expect(EditRecords.load(path: "\(project)/never.swift", sessions: [s]).records.isEmpty)
        // Codex: the item's own diff for that file, and where a moved file came from.
        let item = #"{"timestamp":"2026-10-03T10:00:02.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"FileChange","id":"f1","changes":{"/code/atlas-web/old.swift":{"type":"update","unified_diff":"@@ -1 +1 @@\n-a\n+b\n","move_path":"/code/atlas-web/new.swift"},"/code/atlas-web/other.swift":{"type":"add","content":"x\n"}},"status":"completed"}}}"#
        var cx = HandoffFixtures.session("cx", agent: .codex)
        cx.transcriptPath = SaidFixtures.write([item], "rollout-edits.jsonl", in: TestSandbox.tempDirectory("handoff-edits-codex")).path
        let moved = EditRecords.load(path: "/code/atlas-web/new.swift", sessions: [cx]).records
        #expect(moved.count == 1 && moved.first?.tally.moves == 1 && moved.first?.after == "@@ -1 +1 @@\n-a\n+b\n")
        // Codex's status and where the file came from are fields of its record, read out by Herdway — not its words.
        #expect(moved.first?.said == nil && moved.first?.status == "completed" && moved.first?.movedFrom == "/code/atlas-web/old.swift")
        #expect(HandoffCopy.editRecordFields(try #require(moved.first), agent: .codex) == "Codex recorded the patch as completed · moved from /code/atlas-web/old.swift.")
        #expect(!HandoffCopy.editRecordSpoken(try #require(moved.first), agent: .codex, isRun: false).contains("Codex's words"))
        #expect(EditRecords.load(path: "/code/atlas-web/other.swift", sessions: [cx]).records.first?.tally.creates == 1)
        // The path as a JSON string holds it, in either spelling a writer may use; a transcript whose writer escapes the
        // solidus is read just the same.
        #expect(EditRecords.needle("/a/\"q\".swift") == Array(#"/a/\"q\".swift"#.utf8))
        #expect(EditRecords.escapedNeedle("/a/b.swift") == Array(#"\/a\/b.swift"#.utf8))
        var escaped = s
        escaped.transcriptPath = SaidFixtures.write(lines.map { $0.replacingOccurrences(of: "/", with: "\\/") }, "escaped.jsonl", in: TestSandbox.tempDirectory("handoff-edits-escaped")).path
        #expect(EditRecords.load(path: a, sessions: [escaped]).records.map(\.line) == [2, 6])
        // A long text is cut, and says so.
        let long = [call(1, "t1", "Write", ["file_path": b, "content": "x"]),
                    result(2, "t1", ["type": "create", "filePath": b, "content": String(repeating: "y", count: EditRecords.excerptLimit + 50), "structuredPatch": [], "originalFile": NSNull()])]
        var big = s
        big.transcriptPath = SaidFixtures.write(long, "long.jsonl", in: TestSandbox.tempDirectory("handoff-edits-long")).path
        let cut = try #require(EditRecords.load(path: b, sessions: [big]).records.first)
        #expect(cut.cut && cut.after?.count == EditRecords.excerptLimit)
        var row = s; row.transcriptPath = "db:claude:1"
        #expect(EditRecords.load(path: a, sessions: [row]).unreadable)
    }
}

// MARK: - The model, and the renders

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct HandoffRenderTests {
    private static let schemes: [ColorScheme] = [.light, .dark]
    private let now = Date()

    private func model(_ session: SessionRecord, git: GitSnapshot) -> AppModel {
        let model = AppModel()
        model.sessions.sessions = [session]
        model.sessions.indexedAt = now
        model.git = git
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.rebuildCoverage()
        return model
    }
    private func fixture() -> (SessionRecord, GitSnapshot) {
        var s = HandoffFixtures.session(now: now)
        var files = HandoffFixtures.files
        var memory = HandoffFixtures.tally(creates: 1, created: 14, place: .agentHome, at: now.addingTimeInterval(-7_000)); memory.memory = 1
        files["\(FS.home.path)/.claude/projects/-code-atlas-web/memory/notes.md"] = memory
        var noted = HandoffFixtures.tally(edits: 1, added: 6, removed: 2, at: now.addingTimeInterval(-7_100)); noted.staleRecovered = 1
        files["\(HandoffFixtures.project)/Package.swift"] = noted
        files["\(HandoffFixtures.project)/worktrees/agent-3/src/a.swift"] = HandoffFixtures.tally(edits: 1, added: 2, at: now.addingTimeInterval(-7_100))
        for key in files.keys {
            files[key]?.lastAt = now.addingTimeInterval(-7_200)
            if files[key]?.wasChanged == true { files[key]?.changedAt = now.addingTimeInterval(-7_200) }
        }
        s.fileEdits = files
        s.linesAdded = 980; s.linesRemoved = 260
        let p = HandoffFixtures.project
        let git = HandoffFixtures.snapshot(["\(p)/Sources/Index.swift": .modified, "\(p)/docs/plan.md": .committed, "\(p)/Sources/New.swift": .untracked,
                                            "\(p)/build/report.html": .ignored, "\(p)/Package.swift": .clean, "\(p)/worktrees/agent-3/src/a.swift": .folderGone],
                                           at: now.addingTimeInterval(-240), edited: now.addingTimeInterval(-7_200))
        return (s, git)
    }

    @Test func theChangedBlockRenders() throws {
        let (s, git) = fixture()
        for scheme in Self.schemes {
            try renderForReview(Form { ChangedSection(session: s) { _ in } }.formStyle(.grouped).environmentObject(model(s, git: git))
                                    .preferredColorScheme(scheme).background(HerdwayTheme.canvas),
                                size: NSSize(width: 420, height: 760), name: "handoff-changed-\(scheme)")
        }
        // Git switched off: said once, and no row carries a git word.
        try renderForReview(Form { ChangedSection(session: s) { _ in } }.formStyle(.grouped).environmentObject(model(s, git: GitSnapshot(unavailable: .switchedOff)))
                                .background(HerdwayTheme.canvas), size: NSSize(width: 420, height: 620), name: "handoff-changed-git-off")
        // Not read: a Codex rollout read from its end.
        var tail = HandoffFixtures.session("cx", agent: .codex, now: now, files: nil)
        tail.transcriptFullyParsed = false
        try renderForReview(Form { ChangedSection(session: tail) { _ in } }.formStyle(.grouped).environmentObject(model(tail, git: GitSnapshot()))
                                .background(HerdwayTheme.canvas), size: NSSize(width: 420, height: 160), name: "handoff-changed-not-read")
        try renderForReview(SessionInspector(session: s).environmentObject(model(s, git: git)).background(HerdwayTheme.canvas),
                            size: NSSize(width: 420, height: 1_700), name: "handoff-inspector-whole")
    }

    private func settle(_ until: @escaping () -> Bool) async throws {
        for _ in 0..<150 where !until() { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// VoiceOver reads a row as path, kind, lines, git's word and its time, in that order, and every control by name.
    @Test func voiceOverReadsARowInOrder() async throws {
        let (s, git) = fixture()
        let (window, host) = RightClick.host(Form { ChangedSection(session: s) { _ in } }.formStyle(.grouped).environmentObject(model(s, git: git)),
                                             size: NSSize(width: 420, height: 760))
        defer { window.close() }
        try await settle { host.layoutSubtreeIfNeeded(); return AXTree.words(in: host).contains { $0.hasPrefix("Sources/Index.swift, ") } }
        let words = AXTree.words(in: host)
        let row = try #require(words.first { $0.hasPrefix("Sources/Index.swift, ") }, "\(words.prefix(30))")
        #expect(row.hasPrefix("Sources/Index.swift, edited ×3, plus 41, minus 12, modified, uncommitted, git, as of "))
        #expect(words.contains { $0.hasPrefix("worktrees/agent-3/src/a.swift, edited, plus 2, folder gone, as of ") }, "a gone folder is the file system's word, with its time")
        #expect(words.contains { $0.contains("in Claude Code's memory folder, not in a checkout") })
        let controls = AXTree.controls(in: host)
        #expect(controls.allSatisfy { !$0.words.isEmpty }, "a control VoiceOver can only call \"button\"")
        #expect(controls.contains { $0.words.contains("Reveal Sources/Index.swift in Finder") })
        #expect(controls.contains { $0.words.contains("Show the changes to Sources/Index.swift in conversation") })
        #expect(controls.contains { $0.words.contains("Check again") })
    }

    @Test func theProjectLineTheDoctorCardAndTheSettingRender() throws {
        let (s, git) = fixture()
        let m = model(s, git: git)
        let project = ProjectRecord(path: HandoffFixtures.project, name: "atlas-web", exists: true, isGitRepo: true, agents: [:], localSkillCount: 0, localAgentCount: 0,
                                    localCommandCount: 0, localHookCount: 0, localMCPCount: 0, instructionFileCount: 0, hasProjectMCPJson: false, lastUsed: now)
        #expect(m.editFacts.projects[HandoffFixtures.project]?.uncommittedFiles == 2)
        for scheme in Self.schemes {
            try renderForReview(ProjectChangedLine(project: project).padding(16).environmentObject(m).preferredColorScheme(scheme).background(HerdwayTheme.canvas),
                                size: NSSize(width: 760, height: 60), name: "handoff-project-line-\(scheme)")
        }
        // The card, as the Doctor builds it from the same facts.
        let stopped = try #require(m.editFacts.stopped.first)
        let finding = DoctorEngine.uncommittedEdits(stopped, now: now)
        #expect(finding.title == "Claude Code stopped on its weekly limit with 2 changed files still uncommitted (atlas-web)")
        m.findings = [finding]
        for scheme in Self.schemes {
            try renderForReview(DoctorView().environmentObject(m).preferredColorScheme(scheme).background(HerdwayTheme.canvas),
                                size: NSSize(width: 1_100, height: 760), name: "handoff-doctor-card-\(scheme)")
        }
        // The chip lists it, the report counts it, and the note button is there for the session.
        #expect(m.chipMatches(.editsUncommitted) == [s.id] && m.chipMatches(.changedFiles) == [s.id])
        #expect(HandoffCopy.reportUncommitted(m.editFacts, now: now).hasPrefix("1 session · 2 files (as of "))
        try renderForReview(Form { HandoffNoteButton(session: s); HandoffNoteButton(session: HandoffFixtures.session(agent: .cursor, now: now)) }.formStyle(.grouped)
                                .environmentObject(m).background(HerdwayTheme.canvas), size: NSSize(width: 420, height: 170), name: "handoff-note-button")
    }

    /// The switch: off, nothing is run and every surface says git was not checked.
    @Test func withTheSwitchOffNothingIsAskedAndThatIsSaid() async throws {
        let (s, _) = fixture()
        let defaults = MemoryDefaults(suiteName: TestSandbox.defaultsDomain("handoff"))!
        var stored = Preferences.Stored()
        stored.checkGitForEdits = false
        defaults.set(try JSONEncoder().encode(stored), forKey: "herdway.preferences.v1")
        let m = AppModel(preferences: Preferences(defaults: defaults))
        m.sessions.sessions = [s]
        m.rebuildCoverage()
        let outcome = await m.askGit(index: m.sessions, force: true)
        #expect(outcome == .notAsked("git not checked: Settings ▸ General ▸ Check git for files agents changed is off"))
        #expect(m.git.unavailable == .switchedOff && m.gitTool == nil, "no git was even looked for")
        #expect(m.editFacts.states[s.id] == .notChecked(.switchedOff) && m.chipMatches(.editsUncommitted).isEmpty)
        #expect(m.gitIsStale(for: HandoffFixtures.changed(s)) == false, "and the inspector does not ask either")
        // Switched off a moment ago, with the last scan's answers still in hand and long stale: the switch alone
        // keeps the inspector from asking, before any scan has marked the snapshot.
        m.git = GitSnapshot()
        #expect(m.git.unavailable == nil && m.gitIsStale(for: HandoffFixtures.changed(s)) == false)
        // And with the switch on, the same files with no answer are what the inspector asks about as it opens.
        let asking = AppModel()
        asking.sessions.sessions = [s]
        #expect(asking.preferences.checkGitForEdits && asking.gitIsStale(for: HandoffFixtures.changed(s)))
        // Switched off while a pass is under way: its late answer is not put back over "git not checked".
        let racing = AppModel(preferences: Preferences(defaults: try #require(MemoryDefaults(suiteName: TestSandbox.defaultsDomain("handoff.memory")))))
        #expect(racing.preferences.checkGitForEdits, "on, as it is by default")
        racing.sessions.sessions = [s]
        racing.gitTool = .some("/usr/bin/true")
        let pass = Task { await racing.askGit(index: racing.sessions, force: true) }
        var turns = 0
        while racing.gitQueue == nil, turns < 100_000 { await Task.yield(); turns += 1 }
        #expect(racing.gitQueue != nil, "the pass is under way")
        racing.preferences.checkGitForEdits = false
        #expect(await pass.value == .notAsked("git not checked: Settings ▸ General ▸ Check git for files agents changed is off"))
        #expect(racing.git.unavailable == .switchedOff && racing.editFacts.states[s.id] == .notChecked(.switchedOff))
        // No git that can be run without the install dialog: said as that.
        let on = AppModel()
        on.sessions.sessions = [s]
        on.gitTool = .some(nil)
        #expect(await on.askGit(index: on.sessions, force: true) == .notAsked("git not checked: git is not installed on this Mac"))
        #expect(Preferences.Stored().checkGitForEdits, "on by default")
        #expect(ScanPhase.allCases.firstIndex(of: .git)! > ScanPhase.allCases.firstIndex(of: .usage)! && ScanPhase.allCases.firstIndex(of: .git)! < ScanPhase.allCases.firstIndex(of: .doctor)!)
    }
}
