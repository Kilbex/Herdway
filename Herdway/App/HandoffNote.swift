import Foundation

// MARK: - The handoff note (HANDOFF_PLAN T101)
//
// At a usage limit the advice in the wild is "ask the agent to write down what it did and what comes next, while a
// prompt is left". After the cap no prompt is left — and the records already hold what such a note needs. So Herdway
// composes one, from the session's own words and the index's counts, and puts it on the pasteboard for the person to
// paste into whatever runs next.
//
// Quote, don't summarise (HANDOFF_PLAN §3 rule 3). Every line below the header is a record's words with its speaker
// and time, or a count from the index, or git's word with the time it was read. Herdway writes no sentence of its own
// about the work, says in the header that nothing was generated, and marks every cut. What the next agent makes of it
// is its own (L34): a note is not a session, and the same agent's resume line is offered first.
//
// The note goes to the pasteboard and, for a project whose owner switched work notes on,
// to that project's memory store in Git metadata. No note is stored in the session cache,
// labels, logs, reports or tracked files.

/// Everything a note is made of, gathered before it is built so the building is a pure function of values.
struct HandoffInputs: Sendable {
    struct FileCoverage: Sendable {
        var unreadRuns = 0
        var unplacedEdits = 0
        var pathsCapped = false
        var incomplete = false
        var isIncomplete: Bool { incomplete || unreadRuns > 0 || unplacedEdits > 0 || pathsCapped }
    }

    var session: SessionRecord
    /// The session's files with its spawned runs' folded in (`EditRollup`); nil when not read for edits.
    var files: [ChangedFile]? = nil
    /// The same coverage the inspector shows, including runs whose changes could not be folded into `files`.
    var fileCoverage: FileCoverage? = nil
    var git = GitSnapshot()
    var last = LastWords()
    /// The agent's own sentence for the ending the last turn stopped on, read back from the transcript.
    var endingWords: String? = nil
    /// What a live session is waiting on, in the agent's own word (`LiveTurn.waitingFor`); nil when it is not live or
    /// not waiting.
    var waitingFor: String? = nil
    var now = Date()
}

enum HandoffNote {
    /// The whole note stays under this many characters: what pastes into a prompt without crowding it out.
    static let limit = 4_000
    /// The most characters each quoted section takes before it is cut.
    static let firstPromptLimit = 600, lastPromptLimit = 600, replyLimit = 1_200, recapLimit = 600
    /// The fewest a quoted section is cut down to when the whole would not fit.
    static let quoteFloor = 200
    /// File rows, and the fewest kept when the whole would not fit.
    static let fileRows = 30, fileRowFloor = 8
    /// `SessionRecord.firstPrompt` is the first 300 characters of the prompt: the index's own cut.
    static let indexedPromptLength = 300

    static func cutMarker(_ more: Int) -> String { "… (\(more.formatted()) more characters)" }

    /// `text` at most `limit` characters long, the cut marked with how much was left out.
    static func cut(_ text: String, to limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines) + " " + cutMarker(trimmed.count - limit)
    }

    private static func when(_ at: Date?) -> String { at.map { ", " + Format.date($0) } ?? "" }

    /// A quoted block: who said it and when, then its words, indented so a quotation that itself holds headings or
    /// list marks stays inside its block.
    ///
    /// Split on every line break, not on `"\n"`: Swift reads `"\r\n"` as one character, so a prompt pasted with CRLF line
    /// ends had no line to split and every line after its first sat at column 0, outside the block.
    private static func quoted(_ label: String, _ text: String) -> String {
        label + ":\n" + text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { "    " + $0 }.joined(separator: "\n")
    }

    /// The note, as text.
    static func build(_ input: HandoffInputs) -> String {
        let s = input.session
        let agent = s.agent.displayName
        var head: [String] = [header(now: input.now)]

        // The session line: agent and build, when, where, the branch its records name.
        var line = ["Session: \(agent)" + (s.cliVersion.map { " \($0)" } ?? "")]
        if let started = s.startedAt { line.append("started \(Format.date(started))") }
        if !s.projectPath.isEmpty { line.append(FS.abbreviate(s.projectPath)) }
        if let branch = s.gitBranch?.nonEmpty { line.append("branch \(branch), as \(agent) recorded it") }
        head.append(line.joined(separator: " · "))

        // How the last turn ended, where it did not simply finish — the agent's kind, time, window and reset, then its
        // own sentence when the transcript still holds it.
        if let ending = s.lastTurnEnding {
            var ended = "Ended: " + ([RecordCopy.endingTitle(ending, agent: s.agent)] + RecordCopy.endingDetails(ending, now: input.now)).joined(separator: " · ")
            if let words = input.endingWords?.nonEmpty { ended += "\n" + RecordCopy.agentWords(cut(words, to: 300), agent: s.agent) }
            head.append(ended)
        }
        if let waiting = input.waitingFor.flatMap(LiveStateCopy.reason) {
            head.append("Waiting for you: \(waiting) (\(agent)'s own word, now)")
        }

        // The quoted sections, each with the most it may take.
        struct Quote { var label: String; var text: String; var limit: Int }
        var quotes: [Quote] = []
        // Who wrote a prompt. A spawned run's are the instructions of the session that spawned it: the person typed
        // none of them, and a note that said "you" would put the agent's words in their mouth.
        let asker = s.isChild ? "the session that spawned this run" : "you"
        let firstPrompt = s.firstPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let cutByIndex = s.firstPrompt.count >= indexedPromptLength
        let lastPrompt = input.last.prompt.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        // The one prompt of a session is its first and its last. The index keeps a prompt's first 300 characters and the
        // transcript all of it, so a longer one never equalled itself and was quoted twice — under "First prompt" and
        // again whole under "Last prompt", which read as two prompts and spent a quarter of the note on the copy.
        let onePrompt = lastPrompt.map { $0 == firstPrompt || (cutByIndex && s.userMessages <= 1 && $0.hasPrefix(firstPrompt)) } ?? false
        if onePrompt, let whole = lastPrompt?.nonEmpty {
            quotes.append(Quote(label: "First prompt (\(asker)\(when(s.startedAt)))", text: whole, limit: firstPromptLimit))
        } else if let first = firstPrompt.nonEmpty {
            quotes.append(Quote(label: "First prompt (\(asker)\(when(s.startedAt)))" + (cutByIndex ? " — its first \(indexedPromptLength) characters, as Herdway's index keeps it" : ""),
                                text: first + (cutByIndex ? " …" : ""), limit: firstPromptLimit))
        }
        if let prompt = input.last.prompt, !onePrompt {
            quotes.append(Quote(label: "Last prompt (\(asker)\(when(prompt.at)))", text: prompt.text, limit: lastPromptLimit))
        }
        if let reply = input.last.reply {
            quotes.append(Quote(label: "Last reply (\(agent)\(when(reply.at)))", text: reply.text, limit: replyLimit))
        }
        if let recap = input.last.recap {
            quotes.append(Quote(label: "\(agent)'s recap\(when(recap.at))", text: recap.text, limit: recapLimit))
        }
        var notRead: [String] = []
        if input.last.unreadable { notRead.append("Last prompt and last reply: not read — the transcript could not be read.") }
        else {
            if input.last.promptNotRead { notRead.append("Last prompt: not read — it lies more than \(Format.bytes(Int64(LastWordsReader.noteWalkLimit))) before the end of the transcript.") }
            if input.last.replyNotRead { notRead.append("Last reply: not read — it lies more than \(Format.bytes(Int64(LastWordsReader.noteWalkLimit))) before the end of the transcript.") }
        }

        // The files: the agent's record of each, and git's word with the one time it was read.
        let changed = (input.files ?? []).filter(\.tally.wasChanged)
        let coverage = input.fileCoverage ?? HandoffInputs.FileCoverage(unplacedEdits: s.fileEditsUnplaced ?? 0,
                                                                        pathsCapped: (s.fileEditsBeyondCap ?? 0) > 0)
        var coverageNotes: [String] = []
        if coverage.isIncomplete {
            coverageNotes.append("File coverage is incomplete; the listed files are a minimum.")
            if let runs = HandoffCopy.runsNote(spawnedFiles: 0, unreadRuns: coverage.unreadRuns) { coverageNotes.append(runs) }
            if let unplaced = HandoffCopy.unplacedEdits(coverage.unplacedEdits) { coverageNotes.append(unplaced) }
            if coverage.pathsCapped { coverageNotes.append("Some runs reached the index's path limit; omitted paths may overlap the listed files.") }
        }
        var fileLines: [String] = []
        for file in changed {
            let answer = input.git.unavailable == nil ? input.git.state(of: file.path, tally: file.tally) : nil
            var parts = [HandoffCopy.displayPath(file.path, project: s.projectPath), HandoffCopy.kind(file.tally)]
            if let lines = HandoffCopy.lines(file.tally) { parts.append(lines) }
            if let answer { parts.append(HandoffCopy.wordWithTime(answer.state, at: answer.at, agent: s.agent, memory: file.tally.memory > 0, now: input.now)) }
            fileLines.append("- " + parts.joined(separator: " · "))
        }
        func filesBlock(_ rows: Int) -> String? {
            guard !changed.isEmpty else {
                return input.files == nil ? "Files changed: not read — \(HandoffCopy.notReadReason(s))" : nil
            }
            var out = ["Files \(agent)'s edit tools changed (\(coverage.isIncomplete ? "at least " : "")\(changed.count.formatted()); a command that wrote a file is not listed"
                       + (input.git.unavailable.map { "; " + HandoffCopy.reason($0) } ?? "") + "):"]
            out += fileLines.prefix(rows)
            if changed.count > rows { out.append("- " + HandoffCopy.moreRows(changed.count - rows)) }
            return out.joined(separator: "\n")
        }

        // Commands worth a look: kinds and counts, from the index.
        var tail: [String] = []
        let kinds = CommandReview.Kind.allCases.compactMap { k in (s.commandCounts?[k.rawValue]).flatMap { $0 > 0 ? "\(k.reportLabel) \($0)" : nil } }
        if !kinds.isEmpty { tail.append("Commands worth a look, as \(agent) recorded asking to run them: " + kinds.joined(separator: " · ")) }
        if let resume = SessionResume.line(for: s) { tail.append("Resume in \(agent): " + resume) }

        // Assemble, then make it fit: fewer file rows first, then the longest quotation, and only then a cut of the whole.
        var rows = min(fileRows, changed.count)
        var limits = quotes.map(\.limit)
        func assemble() -> String {
            var blocks = head
            blocks += zip(quotes, limits).map { quoted($0.label, cut($0.text, to: $1)) }
            blocks += notRead
            if !coverageNotes.isEmpty { blocks.append(coverageNotes.joined(separator: " ")) }
            if let files = filesBlock(rows) { blocks.append(files) }
            blocks += tail
            return blocks.joined(separator: "\n\n")
        }
        var note = assemble()
        var guardrail = 0
        while note.count > limit, guardrail < 400 {
            guardrail += 1
            let over = note.count - limit
            if rows > fileRowFloor {
                rows -= 1
            } else if let longest = limits.indices.max(by: { min(limits[$0], quotes[$0].text.count) < min(limits[$1], quotes[$1].text.count) }),
                      min(limits[longest], quotes[longest].text.count) > quoteFloor {
                limits[longest] = max(quoteFloor, min(limits[longest], quotes[longest].text.count) - over - 40)
            } else {
                break
            }
            note = assemble()
        }
        if note.count > limit {
            // Still too long: a path or a first prompt of unusual length. Cut the body, never the resume line.
            let keep = tail.last.map { "\n\n" + $0 } ?? ""
            let body = String(note.dropLast(keep.count))
            let room = max(0, limit - keep.count - 40)
            note = String(body.prefix(room)) + " " + cutMarker(body.count - room) + keep
        }
        return note
    }

    /// "Handoff note · written by Herdway from this session's own records on 2026-10-10 at 10:42 AM · nothing below was generated."
    static func header(now: Date) -> String {
        "Handoff note · written by Herdway from this session's own records on \(day.string(from: now)) at \(Format.clock(now)) · nothing below was generated."
    }

    /// The Gregorian date, whatever calendar the person reads in: the note is pasted to an agent, and under a Thai
    /// locale it said "2569-10-18", under the Japanese calendar "0008-10-18". The clock beside it stays theirs.
    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    // MARK: Offering it

    static let title = "Copy handoff note"
    static let menuSubtitle = "This session's own words and records, to paste into your next one"
    static func help(_ session: SessionRecord) -> String {
        available(session) == nil
            ? "Copy a note made of this session's own words and records — its prompts, its last reply, the files it changed with git's word on each, the resume line — to paste into your next session. Nothing in it is generated, and nothing is saved."
            : (available(session) ?? "")
    }

    /// Why no note can be written for a session, or nil when one can.
    static func available(_ session: SessionRecord) -> String? {
        guard session.agent == .claude || session.agent == .codex else {
            return "Herdway writes a handoff note from Claude Code's and Codex's records only."
        }
        if session.transcriptPath.hasPrefix("db:") { return "This session has no transcript file to read its words from." }
        return nil
    }

    /// The notice at the foot of the window once it is copied. It holds the person's own prompts, so it says to read it.
    static func copiedNotice(characters: Int) -> String {
        "Handoff note copied (\(characters.formatted()) characters). Read it before you paste it: it quotes your prompts."
    }
    static let copiedAnnouncement = "Handoff note copied. It quotes your prompts, so read it before you paste it into your next session."
}

extension AppModel {
    /// What a live session is waiting on now, in the agent's own word, when this record is that session.
    func waitingFor(_ session: SessionRecord) -> String? {
        guard let live = runtime.liveSessions.first(where: { $0.agent == session.agent && $0.sessionId == session.sessionId }),
              case .waiting(let reason, _) = live.state else { return nil }
        return reason ?? "a prompt"
    }

    /// Builds `session`'s handoff note and puts it on the pasteboard, saying so at the foot of the window.
    ///
    /// Through `finder`, the seam the resume line uses, so a test records the note instead of replacing what the
    /// person running the suite last copied. Two reads of the transcript, off the main actor; nothing is written.
    @discardableResult
    func copyHandoffNote(for session: SessionRecord) async -> String? {
        guard !Task.isCancelled, HandoffNote.available(session) == nil else { return nil }
        guard let input = await HandoffGatherer.gather(session: session, members: [session] + treeMembers(of: session).filter { $0.id != session.id }, git: git,
            waitingFor: waitingFor(session)), !Task.isCancelled else { return nil }
        let note = HandoffNote.build(input)
        finder.copy(note)
        noticeRecordID = nil
        actionNotice = HandoffNote.copiedNotice(characters: note.count)
        HerdwayAccessibility.announce(HandoffNote.copiedAnnouncement)
        return note
    }
}
