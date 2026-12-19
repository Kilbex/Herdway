import Darwin
import Foundation

// MARK: - What a live session is doing
//
// The question a person running an agent asks all day is not how full its context is. It is whether the thing is
// still working, has finished, or has been sitting at a permission prompt since they looked away. Live Runtime
// answered with the word the file happened to hold — "busy", "idle" — beside a light that was amber for a session
// hard at work and green for one blocked on a question.
//
// Both agents Herdway follows closely write the answer down themselves, and the sampler already opens the files it
// is in (T81, docs/LIVE_PLAN.md):
//
//   Claude Code   ~/.claude/sessions/<pid>.json    status · waitingFor · statusUpdatedAt
//   Codex         the thread's rollout             task_started · task_complete · turn_aborted
//
// So the state here is never a guess from silence. It is what the agent recorded, with the time it recorded it, or
// it is `running`: the process is alive and nothing more is known.

/// What a live session is doing, in the four words every live surface uses.
enum LiveState: Equatable, Sendable {
    /// The agent has stopped for the person. `reason` is the agent's own word for what it waits on.
    case waiting(reason: String?, since: Date?)
    /// A turn is running.
    case working(since: Date?)
    /// No turn is running and nothing is asked: the prompt is the person's. `ranFor` is the length of the turn
    /// that just ended, where one is known; `problem` the agent's own word for why it did not finish, where it
    /// wrote one (`LiveTurn.problem`).
    case ready(since: Date?, ranFor: TimeInterval?, interrupted: Bool, problem: String? = nil)
    /// The process is alive and the agent records no turn state Herdway reads.
    case running(lastActivity: Date?)

    /// The order live sessions are listed in: what needs the person first, then what is working, then the rest.
    var rank: Int {
        switch self {
        case .waiting: 0
        case .working: 1
        case .ready: 2
        case .running: 3
        }
    }

    var isWaiting: Bool { if case .waiting = self { true } else { false } }
    var isWorking: Bool { if case .working = self { true } else { false } }

    /// A wait the agent names as its own question: a permission prompt, input it needs, a sandbox or worker
    /// request, a goal to confirm — or a wait it gives no name at all.
    ///
    /// "dialog open" is the exception, and by this word alone it is not counted: Claude Code writes it both for a
    /// dialog the person opened themselves and for its own that pause a turn. Which of the two a given wait is
    /// depends on what was running when it began, which only the watch knows — see `LiveNotifier.callsForYou` and
    /// `LiveSession.callsForYou`, which the dot, the badge, the sidebar pulse line and the notice all go by.
    var callsForYou: Bool {
        guard case .waiting = self else { return false }
        return !isDialog
    }

    /// The wait is Claude Code's "dialog open".
    var isDialog: Bool {
        if case .waiting(let reason, _) = self { return reason == "dialog open" }
        return false
    }

    /// When the state began, by the agent's clock.
    var since: Date? {
        switch self {
        case .waiting(_, let since), .working(let since), .ready(let since, _, _, _): since
        case .running: nil
        }
    }
}

extension LiveSession {
    var associatedProjectName: String? {
        if let projectAssociation { return projectAssociation.path.flatMap(Format.projectName) }
        return Format.projectName(cwd)
    }
    /// The session's state: its agent's own record when there is one, `running` otherwise.
    var state: LiveState {
        guard let turn else { return .running(lastActivity: lastActivity) }
        switch turn.phase {
        case .waiting: return .waiting(reason: turn.waitingFor, since: turn.since)
        case .working: return .working(since: turn.since)
        case .ready: return .ready(since: turn.since, ranFor: turn.ranFor, interrupted: turn.interrupted, problem: turn.problem)
        }
    }

    /// Whether the session has stopped for its person: its agent's own question, or a dialog that Herdway saw open
    /// over running work (`waitStoppedWork`, written by the model from `LiveWatch`).
    var callsForYou: Bool { LiveNotifier.callsForYou(state, stoppedWork: waitStoppedWork == true) }

    /// What Herdway remembers a session's turns under (`LiveWatch`).
    ///
    /// For Codex, the thread whatever process holds it: `id` carries the pid, and a thread's holder is looked up
    /// on every sample and can come back unknown for one of them, which must not forget the thread. For Claude
    /// Code the pid is part of it: its session file *is* per process, and one session id held by two processes —
    /// a resumed copy, a parked job — under one key had each overwrite the other on every sample, and announce on
    /// every sample.
    var watchKey: String {
        agent == .claude ? "\(agent.rawValue)|\(sessionId)" + (pid.map { "|\($0)" } ?? "") : "\(agent.rawValue)|\(sessionId)"
    }

    /// The project's folder name, or the session's own name when it has no folder: what a one-line sentence can
    /// afford to call it. A Claude session's name is often a whole sentence.
    var shortName: String {
        associatedProjectName ?? (name.count > 36 ? String(name.prefix(35)) + "…" : name)
    }
}

extension Array where Element == LiveSession {
    /// Waiting first, then working, then the rest — and inside each, the order the sampler gave, so a row does
    /// not change places between two samples of an unchanged machine.
    var orderedByState: [LiveSession] {
        enumerated().sorted { ($0.element.state.rank, $0.offset) < ($1.element.state.rank, $1.offset) }.map(\.element)
    }

    /// The sessions that have stopped for the person (`LiveSession.callsForYou`).
    var waitingForYou: [LiveSession] { filter(\.callsForYou) }
}

/// Group only unambiguous same-host parent ids. A resumed conversation can have two live pids.
struct LiveFamily: Identifiable {
    var parent: LiveSession
    var children: [LiveSession]
    var overlap: Int
    var id: String { parent.id }
    var priority: Int { ([parent] + children).map { $0.state.rank }.min() ?? parent.state.rank }
    var badge: String {
        "\(Format.count(children.count, "subagent")) · \(children.filter { $0.state.isWorking }.count) working, \(children.waitingForYou.count) waiting"
    }

    static func group(_ sessions: [LiveSession]) -> [LiveFamily] {
        let lookup = Dictionary(grouping: sessions) { $0.agent.rawValue + "|" + $0.sessionId }
        var children: [String: [LiveSession]] = [:], parents: [LiveSession] = []
        for item in sessions {
            var current = item, seen: Set<String> = [item.id]
            while let id = current.parentSessionId, let matches = lookup[current.agent.rawValue + "|" + id], matches.count == 1 {
                let next = matches[0]
                guard seen.insert(next.id).inserted else { current = item; break }
                current = next
            }
            if current.id == item.id { parents.append(item) } else { children[current.id, default: []].append(item) }
        }
        let overlaps = Dictionary(grouping: parents.compactMap(\.checkoutPath).filter { !$0.isEmpty }, by: { $0 })
        return parents.map { parent in
            LiveFamily(parent: parent, children: (children[parent.id] ?? []).sorted { ($0.state.rank, $0.id) < ($1.state.rank, $1.id) },
                       overlap: parent.checkoutPath.flatMap { overlaps[$0]?.count } ?? 0)
        }.sorted { ($0.priority, $0.id) < ($1.priority, $1.id) }
    }
}

// MARK: - Claude Code's session file

extension LiveTurn {
    /// The turn state in a Claude Code session file.
    ///
    /// Read from the 2.1.287 binary on 2026-10-04. The interactive app writes `status` and `waitingFor` through
    /// one function (`jhe`): `waiting`, with what for, while an elicitation is queued, a dialog is on top, a
    /// worker or a sandboxed command asks for something, or a local command's own dialog is open (`mio`);
    /// otherwise `busy` while a query is loading or delegated work is active, and `idle` when neither is — or
    /// `shell` for an idle session with a shell still running, which is just as much the person's turn. The
    /// headless path maps the SDK's three states the same way (`yA = {running: "busy", requires_action:
    /// "waiting", idle: "idle"}`). Whoever writes `status` stamps `statusUpdatedAt` beside it (`_Ie`).
    ///
    /// A word this build has not seen is no state at all: the session is then `running`, which is true, rather
    /// than filed under the nearest word that looks right.
    static func claude(status: String?, waitingFor: String?, statusUpdatedAtMs: Double?, now: Date) -> LiveTurn? {
        let phase: Phase
        switch status {
        case "busy": phase = .working
        case "waiting": phase = .waiting
        case "idle", "shell": phase = .ready
        default: return nil
        }
        // A time from a file Herdway does not write: a stamp that is not a number, or is later than now by more
        // than a clock can drift, measures nothing and would print as a negative wait.
        var since: Date?
        if let ms = statusUpdatedAtMs, ms.isFinite, ms > 0 {
            let at = Date(timeIntervalSince1970: ms / 1000)
            if at <= now.addingTimeInterval(60) { since = min(at, now) }
        }
        let reason = waitingFor?.trimmingCharacters(in: .whitespacesAndNewlines)
        return LiveTurn(phase: phase, since: since,
                        waitingFor: phase == .waiting ? (reason?.isEmpty == false ? reason : nil) : nil)
    }
}

// MARK: - Codex's rollout

/// Both the turn and its context must follow the same file. A replacement can preserve
/// size and modification time, and an append can share a timestamp with the previous write.
struct LiveTranscriptStamp: Sendable, Equatable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modified: Date

    init?(_ handle: FileHandle) {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
        self.init(info)
    }

    init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        self.init(info)
    }

    private init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
    }

    /// A changed timestamp without growth can mean an in-place rewrite, even at exactly the old length.
    func continues(_ previous: Self) -> Bool {
        device == previous.device && inode == previous.inode && (size > previous.size || self == previous)
    }
}

/// Where Herdway has read a Codex rollout's turn events up to, and what the last one said.
///
/// A rollout normally grows by appending, so the newest turn event is found once and then followed: each
/// sample reads only the bytes written since the last one, unless the file was replaced or truncated.
/// Re-reading a tail could not do this job. A turn that has been running for ten minutes has written megabytes
/// since its `task_started`, so the event that says it is
/// working is nowhere near the end of the file — in 2 of this Mac's 373 newest rollouts even the *last* event of
/// a finished thread is more than 256 KB from the end.
struct CodexTurnCursor: Sendable, Equatable {
    /// The byte just past the last complete line read.
    var offset: UInt64 = 0
    /// The newest turn event at or before `offset`. Nil when the file holds none as far back as was read.
    var turn: LiveTurn?
    var source: LiveTranscriptStamp? = nil
}

extension CodexSessions {
    /// How far back a first look goes for the newest turn event, in growing steps. The last step bounds the cost
    /// of meeting a thread mid-turn: one read of at most this much, once per thread.
    static let turnLookbackSteps = [256 * 1024, 4 << 20, 32 << 20]
    /// How much a rollout may have grown between two samples and still be read forward from the cursor. Past it
    /// the file is met again from the end, which finds the same event with less to read.
    static let turnForwardLimit: UInt64 = 32 << 20

    /// The newest turn event in a run of rollout records, or nil when there is none.
    ///
    /// The last event wins, whatever turn it names. Starts are not paired with ends: a sub-agent's rollout opens
    /// with a copy of its parent's history, so it holds the parent's `task_started` (its `root_turn_id` names the
    /// root thread's turn) with no end of its own — `start A · start B (root A) · complete B` is the usual shape,
    /// 48 of the 56 such starts in the 400 newest rollouts here — and pairing would leave that thread "working"
    /// forever. No tool or reasoning record follows an end event before the next start in any of the 400.
    ///
    /// An end is not always a finish. `task_complete` carries `error` when the turn completed unsuccessfully
    /// (codex-rs `protocol.rs`, `TurnCompleteEvent`): `{codex_error_info, message}` in 76 of 909 completions here
    /// — the usage limit, an overloaded server. Its kind is kept as the turn's `problem`; its message, which is
    /// free text, is not. A `turn_aborted` whose reason is not `interrupted` (`replaced`, `review_ended`,
    /// `budget_limited`) was not the person's doing either, and its reason is the problem.
    static func liveTurn(in data: Data) -> LiveTurn? {
        var newest: LiveTurn?
        JSONL.forEachLine(in: data) { line in
            guard JSONL.contains(line, "\"task_started\"") || JSONL.contains(line, "\"task_complete\"") || JSONL.contains(line, "\"turn_aborted\""),
                  let record = JSONL.object(line), record.string("type") == "event_msg",
                  let payload = record["payload"] as? [String: Any], let kind = payload.string("type") else { return true }
            // The record's own stamp is the fallback: `started_at` and `completed_at` are whole seconds since
            // 1970 where Codex writes them, and older builds wrote the event without either.
            let stamped = ClaudeTranscripts.date(record.string("timestamp"))
            func seconds(_ key: String) -> Date? {
                payload.double(key).flatMap { Date(recordedSeconds: $0) }
            }
            let ranFor = payload.double("duration_ms").flatMap { $0.isFinite && $0 >= 0 ? $0 / 1000 : nil }
            let id = payload.string("turn_id")
            switch kind {
            case "task_started":
                newest = LiveTurn(phase: .working, since: seconds("started_at") ?? stamped, turnID: id)
            case "task_complete":
                // The word the thread's row files the ending under (`TurnEnding.codexError`); the message is not kept.
                let problem = TurnEnding.codexError(payload["error"]).map { $0.code ?? "error" }
                newest = LiveTurn(finished: problem == nil && (payload["error"] == nil || payload["error"] is NSNull), phase: .ready, since: seconds("completed_at") ?? stamped, ranFor: ranFor, problem: problem, turnID: id)
            case "turn_aborted":
                let reason = payload.string("reason")
                let byPerson = reason == nil || reason == "interrupted"
                newest = LiveTurn(phase: .ready, since: seconds("completed_at") ?? stamped, ranFor: ranFor,
                                  interrupted: byPerson, problem: byPerson ? nil : reason, turnID: id)
            default: break
            }
            return true
        }
        return newest
    }

    /// Follows `url` from `cursor`, or meets it for the first time, and says where the reading now stands — or
    /// nil when the file could not be read at all.
    ///
    /// A file that cannot be opened says nothing about its turns, and the caller must be able to tell that from a
    /// file with nothing new in it: handed back the old cursor, the monitor filed it under the file's new
    /// modification time and did not look again until the file changed — and if the read that failed was the one
    /// holding `task_complete`, the thread stayed "working" for as long as it then sat idle. A record still being
    /// written — the bytes after the last newline — is left for the next sample.
    static func followTurn(rollout url: URL, from cursor: CodexTurnCursor?) -> CodexTurnCursor? {
        guard let handle = FS.openForReading(url) else { return nil }
        defer { try? handle.close() }
        guard let source = LiveTranscriptStamp(handle), let size = UInt64(exactly: source.size) else { return nil }
        if let cursor, let previous = cursor.source, source.continues(previous), size >= cursor.offset, size - cursor.offset <= turnForwardLimit {
            guard size > cursor.offset else { return cursor }
            guard let (data, _) = read(handle, from: cursor.offset, to: size, firstLineIsWhole: true) else { return nil }
            return CodexTurnCursor(offset: cursor.offset + UInt64(data.count), turn: liveTurn(in: data) ?? cursor.turn, source: source)
        }
        // First meeting — or the file was replaced, is shorter than where the reading stood, or grew past the
        // forward limit. Look back from the end until a turn event appears.
        var end = size
        for step in turnLookbackSteps {
            let start = size > UInt64(step) ? size - UInt64(step) : 0
            guard let (data, readEnd) = read(handle, from: start, to: size, firstLineIsWhole: start == 0) else { return nil }
            end = readEnd
            if let turn = liveTurn(in: data) { return CodexTurnCursor(offset: end, turn: turn, source: source) }
            if start == 0 { break }
        }
        return CodexTurnCursor(offset: end, turn: nil, source: source)
    }

    /// The whole lines in `[start, end)`, and the offset just past the last of them.
    ///
    /// A window that begins mid-file begins mid-record, so everything up to its first newline is dropped — unless
    /// the byte before the window is itself a newline, which `JSONL.tail` checks for the same reason: skipping
    /// unconditionally discards a record that was whole.
    private static func read(_ handle: FileHandle, from start: UInt64, to end: UInt64, firstLineIsWhole: Bool) -> (Data, UInt64)? {
        guard end >= start else { return nil }
        do {
            let lead: UInt64 = (!firstLineIsWhole && start > 0) ? 1 : 0
            try handle.seek(toOffset: start - lead)
            let wanted = Int(end - start + lead)
            var data = try autoreleasepool { try handle.read(upToCount: wanted) } ?? Data()
            var base = start - lead
            if !firstLineIsWhole {
                guard let newline = data.firstIndex(of: 0x0A) else { return (Data(), end) }
                base += UInt64(newline + 1 - data.startIndex)
                data = data[(newline + 1)...]
            }
            guard let last = data.lastIndex(of: 0x0A) else { return (Data(), base) }
            let whole = data[data.startIndex...last]
            return (whole, base + UInt64(whole.count))
        } catch {
            return nil
        }
    }
}

// MARK: - Words

/// The sentences every live surface prints, so the menu bar, the Overview and Live Runtime cannot describe one
/// session three ways.
enum LiveStateCopy {
    static func label(_ state: LiveState) -> String {
        switch state {
        case .waiting: HerdwayL10n.string("Waiting for you")
        case .working: HerdwayL10n.string("Working")
        case .ready: HerdwayL10n.string("Ready")
        case .running: HerdwayL10n.string("Running")
        }
    }

    /// What the agent is waiting on, in a few words. Claude Code's own words are kept where they already read
    /// well, and a word this build has never seen is printed as written rather than dropped.
    static func reason(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        switch raw {
        case "permission prompt": return HerdwayL10n.string("permission prompt")
        case "input needed": return HerdwayL10n.string("a question for you")
        case "dialog open": return HerdwayL10n.string("a dialog is open")
        case "sandbox request": return HerdwayL10n.string("sandbox request")
        case "worker request": return HerdwayL10n.string("a sub-agent's request")
        case "goal proposal": return HerdwayL10n.string("a goal to confirm")
        default: return raw.count > 40 ? String(raw.prefix(39)) + "…" : raw
        }
    }

    /// Why a turn ended without finishing, in a few words: `TurnEnding.liveWords`, the table the Sessions column's kinds
    /// are held against (RECORD_PLAN T89), so a live card and the history cannot describe one ending two ways.
    static func problem(_ raw: String) -> String { TurnEnding.liveWords(code: raw) }

    /// "turn ended with an error", "turn ended: usage limit reached".
    static func ending(_ raw: String) -> String {
        let words = problem(raw)
        return words == "an error" ? HerdwayL10n.string("turn ended with an error") : HerdwayL10n.format("turn ended: %@", HerdwayL10n.string(words))
    }

    /// How long, as a counter reads: whole units, rounded down, so "1 min" is never said at 45 seconds.
    static func elapsed(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return "—" }
        let s = max(0, seconds).clampedInt
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min" }
        if s < 48 * 3600 {
            let minutes = (s % 3600) / 60
            return minutes == 0 ? "\(s / 3600) h" : "\(s / 3600) h \(minutes) min"
        }
        return "\(s / 86_400) d"
    }

    /// What follows the label: what it waits on, how long it has been so, how long the last turn ran.
    static func detail(_ state: LiveState, now: Date) -> [String] {
        func held(_ since: Date?) -> String? { since.map { elapsed(now.timeIntervalSince($0)) } }
        switch state {
        case .waiting(let raw, let since):
            return [reason(raw), held(since)].compactMap { $0 }
        case .working(let since):
            return [held(since)].compactMap { $0 }
        case .ready(let since, let ranFor, let interrupted, let problem):
            return [problem.map(ending) ?? (interrupted ? HerdwayL10n.string("turn stopped") : nil), held(since),
                    ranFor.flatMap { $0 >= 1 ? HerdwayL10n.format("last turn %@", elapsed($0)) : nil }].compactMap { $0 }
        case .running(let lastActivity):
            return [lastActivity.map { HerdwayL10n.format("last wrote %@", Format.relative($0, to: now)) }].compactMap { $0 }
        }
    }

    /// "Waiting for you · permission prompt · 2 min".
    static func line(_ state: LiveState, now: Date) -> String {
        ([label(state)] + detail(state, now: now)).joined(separator: " · ")
    }

    /// The sentence VoiceOver reads for a session's row.
    static func spoken(_ session: LiveSession, now: Date) -> String {
        "\(session.name), \(session.agent.displayName): " + ([label(session.state)] + detail(session.state, now: now)).joined(separator: ", ")
    }

    /// The one sentence a status line has room for when something waits, or nil when nothing does. `names` are
    /// the waiting sessions' short names, in the order they are listed.
    static func headline(waiting names: [String]) -> String? {
        switch names.count {
        case 0: nil
        case 1: HerdwayL10n.format("%@ is waiting for you", names[0])
        default: HerdwayL10n.format("%lld sessions are waiting for you", names.count)
        }
    }

    static func headline(_ sessions: [LiveSession]) -> String? { headline(waiting: sessions.waitingForYou.map(\.shortName)) }

    /// The legend behind Live Runtime's ⓘ: each word, and where it comes from.
    static var legend: [(term: String, meaning: String)] {
        [
            (HerdwayL10n.string("Waiting for you"), HerdwayL10n.string("Claude Code stopped for a permission prompt, a question or a dialog, and wrote that in its session file. A dialog counts only when Herdway saw it open over running work; one on a session where nothing was running, or already open when Herdway first saw the session, is shown and raises nothing.")),
            (HerdwayL10n.string("Working"), HerdwayL10n.string("A turn is running. Claude Code's session file says so; for Codex, its rollout holds a turn that started and has not ended.")),
            (HerdwayL10n.string("Ready"), HerdwayL10n.string("No turn is running and nothing is being asked. The time is how long it has been so; a turn you stopped, or one the agent recorded an error for, says so.")),
            (HerdwayL10n.string("Running"), HerdwayL10n.string("The process is alive, and Herdway has no turn state for it: this agent records none it reads, or the record has not been found.")),
        ]
    }
    /// What the states cannot say, stated once beside the legend.
    static var legendLimit: String { HerdwayL10n.string("Codex does not write approval prompts to its rollout, so a Codex thread waiting on one reads Working. Each state is the agent's own record with the time it wrote it — Herdway infers none from silence.") }
}
