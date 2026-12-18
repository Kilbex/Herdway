import Foundation

// MARK: - A session that comes to you
//
// A state on a screen nobody is looking at helps nobody. The cost of a permission prompt is not the prompt, it is
// the ten minutes the agent sat at it while its person read something else; the cost of a long turn is the
// minutes after it ended before anyone noticed. `LiveState` says which of those a session is in; this says so
// once, at the moment it becomes worth saying (T82, docs/LIVE_PLAN.md).
//
// Two things are said and nothing else:
//
//   - a session has been **waiting for you** — the agent stopped for a permission prompt, a question or a dialog
//     of its own, and nobody answered for `waitGrace`;
//   - a turn that ran at least the person's chosen time has **ended** — finished, or stopped by an error the
//     agent recorded, and the notice says which.
//
// Each is said once per wait and once per turn. What was already true when Herdway started watching is a baseline,
// not news. A notice is for someone who is somewhere else: while the terminal the session runs in is the app in
// front, a wait is given longer before it is announced, and an ended turn is not announced at all. And the
// decision is pure — sessions, what was seen before, which app is in front and a clock in; notices and the new
// memory out — so every rule below is asserted without a notification center.
//
// An independent review of the first version (2026-10-04) found it saying things the records did not support: a
// turn that hit the usage limit "finished"; wall time between two stamps "worked"; a session paused mid-turn by
// Claude Code's own dialog never announced, because the word for that dialog is the word for one the person
// opened. Each rule that answers one of those says so where it is written.

/// One notification about one live session.
struct LiveNotice: Equatable, Sendable, Identifiable {
    enum Kind: String, Sendable {
        /// The agent stopped for the person and has been waiting.
        case waiting
        /// A long turn ended.
        case finished
    }
    /// Starts with `LiveNotice.idPrefix`, which is how a click on it is told from a click on a quota notice.
    let id: String
    let kind: Kind
    /// `LiveSession.watchKey` of the session it is about, so a click can find that session's app.
    let sessionID: String
    let title: String
    let body: String

    static let idPrefix = "live|"
}

/// What Herdway has seen of each live session's turns: enough to say a thing once, and to know how long a turn ran
/// when the agent's own record does not carry that number. Held in memory only — a session's turn does not outlive
/// the process watching it, and a relaunch starts from a fresh baseline rather than replaying what it missed.
struct LiveWatch: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var phase: LiveTurn.Phase
        /// The agent's own stamp for the phase, and its id for the turn where it writes one.
        var since: Date?
        var turnID: String?
        /// When this watch first saw the wait or the end now showing: the clock to fall back on when the agent
        /// wrote none, and the one an end is settled against.
        var seenAt: Date
        /// How many samples in a row have not held the session. One that misses it is not the session ending
        /// (`LiveNotifier.absenceLimit`).
        var missed = 0
        /// When the stretch of work now running — or just ended — began. Carried through a wait and back,
        /// because a permission prompt in the middle of a turn does not start a new one, and through an end that
        /// did not stand (`LiveNotifier.settle`), because the next turn of a goal is the same piece of work.
        var turnStartedAt: Date?
        /// True when `turnStartedAt` is only the earliest moment this watch can vouch for — the turn was already
        /// running when Herdway met the session — so the length it gives is "at least".
        var startIsLowerBound = false
        /// The stretch holds more than one of the agent's turns, so no single turn's own figure is its length.
        var continued = false
        /// The wait now showing began while a turn was running.
        var waitStoppedWork = false
        /// The wait now showing has been announced, or is not one to announce.
        var waitSaid = false
        /// The notice posted for the wait now showing, to take back out of Notification Center once it is answered.
        var waitNoticeID: String?
        /// The stretch that last ended: how long it ran, whether that is the span this watch saw rather than the
        /// agent's own figure, whether it is only a lower bound, and whether its end has been announced or is not
        /// one to announce.
        var ranFor: TimeInterval?
        var ranForIsWatched = false
        var ranForIsLowerBound = false
        var interrupted = false
        var finishSaid = true
    }
    var entries: [String: Entry] = [:]
    /// False until the first sample has been taken as the baseline.
    var primed = false
}

enum LiveNotifier {
    /// How long a session waits before Herdway says so. Someone at the terminal answers a prompt in less; the
    /// notice is for the person who is not there.
    static let waitGrace: TimeInterval = 20
    /// The same, while the terminal the session runs in is frontmost (`LiveHostApp.keepsSessionInView`). Someone
    /// reading a long diff before allowing it takes more than twenty seconds and is not absent; someone in
    /// another tab of the same terminal is, and is told once this has passed.
    static let waitGraceInFront: TimeInterval = 90
    /// The grace for a "dialog open" wait, wherever its app is: see `callsForYou`.
    static var dialogGrace: TimeInterval { waitGraceInFront }
    /// How long a turn's end must stand before it is announced. Codex starts the next turn of a goal within a
    /// second of finishing the last, and Claude Code goes idle for an instant between a turn and a queued prompt;
    /// neither is the agent handing back.
    static let settle: TimeInterval = 4
    /// How many samples in a row may miss a session and it still be the same session when it returns. Claude Code
    /// rewrites its session file in place, at exactly the moments its state changes, and a sample that reads half
    /// of one skips the session; forgetting it there announced a wait a second time, and announced a wait that
    /// had been the baseline at launch. Counted in samples, not seconds: the interval between two is the person's
    /// to set, from one second to thirty.
    static let absenceLimit = 2
    /// The turn lengths Settings offers, in minutes, and the default.
    static let turnChoices = [1, 3, 5, 10]
    static let defaultTurnMinutes = 3

    struct Settings: Equatable, Sendable {
        var waiting = true
        var finished = true
        var minimumTurn: TimeInterval = TimeInterval(defaultTurnMinutes * 60)
    }

    struct Decision: Equatable, Sendable {
        var deliver: [LiveNotice] = []
        /// Waiting notices whose wait is over — answered, or the session gone — to remove from Notification
        /// Center: "is waiting for you" left standing after the answer is a claim that stopped being true.
        var withdraw: [String] = []
        var watch: LiveWatch
    }

    /// Whether a wait is one to raise the dot and a notice for: any wait the agent names as its own question, and
    /// a "dialog open" that began while a turn was running.
    ///
    /// Claude Code writes "dialog open" both for a dialog the person opened themselves — `/config`, `/model`, the
    /// resume picker (`isShowingLocalJSXCommand` in `mio`) — and for its own: "Session paused" on a usage limit,
    /// the managed-settings review, the auto-mode billing notice (`topDialogWaitingFor`, read from the 2.1.287
    /// binary). The word cannot tell them apart. What was happening when it opened narrows it: a dialog on an
    /// idle session blocks nothing, and one that opens over running work may be the agent's own, pausing the
    /// turn. May be — 36 of Claude Code's commands can be opened mid-turn (`/model`, `/usage`, `/hooks`…), and
    /// that is the same word too, with the turn carrying on behind it. So such a wait is counted, and announced
    /// only after the longer grace (`dialogGrace`): a dialog someone opened to change the model is closed long
    /// before, and one the agent is paused behind is still there.
    static func callsForYou(_ state: LiveState, stoppedWork: Bool) -> Bool {
        guard case .waiting = state else { return false }
        return state.callsForYou || stoppedWork
    }

    /// Pure: the live sessions, what was seen before, the switches, the frontmost app and a clock in; what to say
    /// and the new memory out. `frontmost` is the pid of the app in front, compared with each session's `hostApp`;
    /// a session with no app above it — under tmux, over ssh — is never in front. `room` is the cached quota snapshot and
    /// the agents installed here, for the one clause an ended notice gains when its turn ended on a limit
    /// (`RoomElsewhere`, HANDOFF_PLAN T100); nil says nothing about any other agent.
    static func decide(_ sessions: [LiveSession], watch previous: LiveWatch, settings: Settings, frontmost: Int32? = nil,
                       room: RoomElsewhere.Source? = nil, now: Date) -> Decision {
        var watch = LiveWatch(entries: [:], primed: true)
        var deliver: [LiveNotice] = []
        var withdraw: [String] = []
        var present: Set<String> = []
        for session in sessions {
            guard let turn = session.turn else { continue }
            let key = session.watchKey
            // Two rows under one key — one session id held by two processes of an agent whose key carries no pid
            // — would overwrite each other on every sample and announce on every sample. The first speaks.
            guard present.insert(key).inserted else { continue }
            var entry: LiveWatch.Entry
            if let seen = previous.entries[key] {
                entry = advanced(seen, to: turn, asks: session.state.callsForYou, now: now)
                if let id = seen.waitNoticeID, entry.waitNoticeID == nil { withdraw.append(id) }
            } else {
                // Met for the first time. At launch whatever it is doing is the baseline: a wait that began an
                // hour ago is not announced now, and a ready session has ended nothing this watch saw. A session
                // that appears later is new work, and a wait in it is news.
                entry = LiveWatch.Entry(phase: turn.phase, since: turn.since, turnID: turn.turnID, seenAt: now)
                if turn.phase == .working {
                    // Claude's stamp is when the state was last entered, which is the turn's start only if no
                    // prompt interrupted it before this watch began; Codex's is the turn's own start.
                    entry.turnStartedAt = turn.since ?? now
                    entry.startIsLowerBound = session.agent != .codex
                } else if turn.phase == .waiting, session.state.callsForYou {
                    // The agent stopped a turn to ask: one is running, from some moment before now.
                    entry.turnStartedAt = now
                    entry.startIsLowerBound = true
                } else if turn.phase == .waiting {
                    // A dialog, with or without a turn under it: a turn seen once it closes may have begun before.
                    entry.startIsLowerBound = true
                }
                entry.waitSaid = !previous.primed
            }
            entry.missed = 0
            // A spawned run's turns are its parent's business: listed, never announced.
            let announces = session.spawned != true
            let inFront = frontmost != nil && session.hostApp?.pid == frontmost && session.hostApp?.keepsSessionInView == true
            // A wait worth saying: one that calls for the person, standing for the grace period.
            let grace = session.state.isDialog ? dialogGrace : inFront ? waitGraceInFront : waitGrace
            if entry.phase == .waiting, !entry.waitSaid, callsForYou(session.state, stoppedWork: entry.waitStoppedWork),
               now.timeIntervalSince(entry.since ?? entry.seenAt) >= grace {
                entry.waitSaid = true
                if settings.waiting, announces {
                    let notice = waitingNotice(session, since: entry.since ?? entry.seenAt)
                    entry.waitNoticeID = notice.id
                    deliver.append(notice)
                }
            }
            // An end worth saying: the turn ended, stayed ended, was not stopped by the person, ran long enough,
            // and ended while its person was elsewhere. It is decided once, when the end has settled: a turn
            // that ended in front of someone is not announced later for their having looked away.
            if entry.phase == .ready, !entry.finishSaid, now.timeIntervalSince(entry.seenAt) >= settle {
                entry.finishSaid = true
                if settings.finished, announces, !inFront, !(turn.interrupted || entry.interrupted),
                   let ranFor = entry.ranFor, ranFor >= settings.minimumTurn {
                    deliver.append(endedNotice(session, ranFor: ranFor, watched: entry.ranForIsWatched, atLeast: entry.ranForIsLowerBound,
                                               key: turn.turnID ?? String((entry.since ?? entry.seenAt).timeIntervalSince1970.clampedInt),
                                               room: room.flatMap { RoomElsewhere.sentence(afterLive: session.state, agent: session.agent, source: $0, now: now) }))
                }
            }
            watch.entries[key] = entry
        }
        // A session missing from this sample is carried for a couple more before it is forgotten; one that has
        // gone for good takes its standing notice with it.
        for (key, var entry) in previous.entries where !present.contains(key) {
            entry.missed += 1
            if entry.missed <= absenceLimit { watch.entries[key] = entry }
            else if let id = entry.waitNoticeID { withdraw.append(id) }
        }
        return Decision(deliver: deliver, withdraw: withdraw.sorted(), watch: watch)
    }

    /// `seen` moved on by one sample of the same session. `asks` is whether the agent's own word for the wait
    /// names a question of its own (`LiveState.callsForYou`).
    private static func advanced(_ seen: LiveWatch.Entry, to turn: LiveTurn, asks: Bool, now: Date) -> LiveWatch.Entry {
        // The same phase, entered at the same moment, in the same turn: nothing happened.
        if seen.phase == turn.phase, seen.since == turn.since, seen.turnID == turn.turnID { return seen }
        var entry = seen
        entry.phase = turn.phase
        entry.since = turn.since
        entry.turnID = turn.turnID
        let newTurn = seen.turnID != turn.turnID
        if seen.phase != turn.phase || newTurn { entry.seenAt = now }
        switch turn.phase {
        case .working:
            // A wait with no turn under it — a dialog on an idle session, or one this watch met already open — is
            // left for a turn as surely as ready is. Missing it lost the start of a turn prompted within one sample
            // of closing `/model`, and with it the turn's end (review, 2026-10-04).
            let afterIdleWait = seen.phase == .waiting && seen.turnStartedAt == nil
            if seen.phase == .ready || afterIdleWait || (seen.turnID != nil && turn.turnID != nil && newTurn) {
                // A new turn. One that starts before the last one's end has stood for `settle` continues the same
                // stretch of work and keeps its start; any other begins at the agent's stamp, which this watch
                // saw written.
                if seen.turnStartedAt != nil && (seen.phase != .ready || !seen.finishSaid) {
                    entry.continued = true
                } else {
                    entry.turnStartedAt = turn.since ?? now
                    // A dialog met already open may have stood over a running turn: its start is then a bound.
                    entry.startIsLowerBound = afterIdleWait && seen.startIsLowerBound
                    entry.continued = false
                }
                entry.ranFor = nil
                entry.interrupted = false
                entry.finishSaid = true
            }
            entry.waitSaid = false
            entry.waitStoppedWork = false
            entry.waitNoticeID = nil
        case .waiting:
            if seen.phase != .waiting {
                entry.waitSaid = false
                entry.waitNoticeID = nil
                entry.waitStoppedWork = seen.phase == .working
                if seen.phase == .ready {
                    // Straight from ready to a wait. When the agent is the one asking, a turn began and reached
                    // its question between two samples; when it is a dialog on an idle session, no turn is running
                    // at all, and closing the dialog must not read as a turn ending.
                    entry.turnStartedAt = asks ? now : nil
                    entry.startIsLowerBound = asks
                    entry.continued = false
                    entry.ranFor = nil
                    entry.finishSaid = true
                }
            } else if seen.since != turn.since {
                // The same phase with a new stamp. Claude Code stamps `statusUpdatedAt` only when it writes
                // `status` (`_Ie`), and writes it only when the status or what it waits for changed — so this is
                // another wait: the first was answered, work ran and stopped again inside one sample, or the
                // question itself changed. Treating it as the wait already announced left a second prompt
                // unannounced for as long as it stood.
                entry.waitSaid = false
                entry.waitNoticeID = nil
                entry.seenAt = now
                // What lay between the two waits was never sampled, so the turn facts the first one left are not
                // the second's. The agent asking over a wait that had no turn under it (a dialog on an idle session)
                // means a turn began unseen, exactly as it does straight from ready: without a start here, the turn's
                // end was measured from the answer and announced short, or not at all. And a dialog that follows
                // another wait was not seen opening over work, so it is the person's own, not the agent waiting.
                if asks, entry.turnStartedAt == nil {
                    entry.turnStartedAt = now
                    entry.startIsLowerBound = true
                    entry.continued = false
                    entry.ranFor = nil
                    entry.finishSaid = true
                } else if !asks {
                    entry.waitStoppedWork = false
                }
            }
        case .ready:
            entry.waitSaid = false
            entry.waitStoppedWork = false
            entry.waitNoticeID = nil
            // Another turn, ended, where the last sample saw one working, waiting or not yet settled: the next turn began
            // and ended between two samples. That is one stretch of work, as it is when the next turn is seen working
            // (`.working` above), and it is measured from the stretch's start. Judged by the last turn's own figure, a
            // ten-minute goal whose last turn took twenty seconds went unannounced — when sampled every half minute,
            // and not when sampled every two seconds.
            let unseenTurn = newTurn && seen.turnID != nil && turn.turnID != nil && seen.turnStartedAt != nil
            if seen.phase != .ready {
                if unseenTurn { entry.continued = true }
                ended(&entry, turn: turn, startedAt: seen.turnStartedAt, startIsLowerBound: seen.startIsLowerBound, now: now)
            } else if newTurn {
                // One ended turn replaced by another between two samples: a turn this watch never saw working.
                if unseenTurn && !seen.finishSaid { entry.continued = true }
                ended(&entry, turn: turn, startedAt: seen.finishSaid ? nil : seen.turnStartedAt,
                      startIsLowerBound: seen.startIsLowerBound, now: now)
            }
        }
        return entry
    }

    /// Records the end of a stretch of work and how long it ran.
    ///
    /// The agent's own figure, where it wrote one and the stretch is that one turn: Codex's `duration_ms` is the
    /// turn's length as Codex counts it, and on this Mac it is shorter than the span between the turn's two stamps
    /// in 31 turns — by as much as 35,164 s — so the span is not a substitute for it. The span this watch saw
    /// otherwise: for Claude Code, whose file records no length, and for a goal that ran several turns, whose
    /// last turn is shorter than the goal. The two are different quantities and the notice words them differently.
    private static func ended(_ entry: inout LiveWatch.Entry, turn: LiveTurn, startedAt: Date?, startIsLowerBound: Bool, now: Date) {
        let watched = startedAt.map { max(0, (turn.since ?? now).timeIntervalSince($0)) }
        if let recorded = turn.ranFor, !(entry.continued && watched != nil) {
            entry.ranFor = recorded
            entry.ranForIsWatched = false
            entry.ranForIsLowerBound = false
        } else {
            entry.ranFor = watched
            entry.ranForIsWatched = watched != nil
            entry.ranForIsLowerBound = watched != nil && startIsLowerBound
        }
        if startedAt == nil { entry.turnStartedAt = nil }
        entry.interrupted = turn.interrupted
        entry.finishSaid = false
    }

    // MARK: Words

    /// "atlas-web — Investigate dashboard layout shift", or the name alone when the session has no folder or is
    /// named after it.
    static func subject(_ session: LiveSession) -> String {
        guard let project = session.associatedProjectName, project != session.name else { return session.name }
        return "\(project) — \(session.name)"
    }

    static func waitingNotice(_ session: LiveSession, since: Date) -> LiveNotice {
        var body = subject(session)
        if case .waiting(let raw, _) = session.state, let reason = LiveStateCopy.reason(raw) { body += " · \(reason)" }
        return LiveNotice(id: "\(LiveNotice.idPrefix)waiting|\(session.watchKey)|\(since.timeIntervalSince1970.clampedInt)",
                          kind: .waiting, sessionID: session.watchKey,
                          title: "\(session.agent.displayName) is waiting for you", body: body)
    }

    /// The notice for a turn that ended: "finished" only when the agent recorded no problem, and the length in
    /// words that say what was measured — "turn ran 14 min" for the agent's own figure, "after 32 min" for the
    /// span between the turn starting and ending, which includes any time it spent waiting. Neither says "worked".
    ///
    /// `room` is the other agent's cached window for a turn that ended on a limit (`RoomElsewhere`, HANDOFF_PLAN T100):
    /// one clause, once, after everything else — and only while the whole body stays under `endedBodyLimit`. A body
    /// that would not fit shortens the session's name first, and loses the clause only when that is not enough; never
    /// the ending: the ending is the news, the reading is beside it.
    static func endedNotice(_ session: LiveSession, ranFor: TimeInterval, watched: Bool, atLeast: Bool, key: String,
                            room: String? = nil) -> LiveNotice {
        let problem = session.turn?.problem
        let verb = problem == nil ? (session.turn?.finished == true ? "finished" : "ended") : "stopped"
        let title = session.associatedProjectName.map { "\(session.agent.displayName) \(verb) in \($0)" }
            ?? "\(session.agent.displayName) \(verb) a turn"
        let length = watched ? "after \(atLeast ? "at least " : "")\(LiveStateCopy.elapsed(ranFor))" : "turn ran \(LiveStateCopy.elapsed(ranFor))"
        let parts = [session.name, problem.map(LiveStateCopy.ending), length].compactMap { $0 }
        var body = parts.joined(separator: " · ")
        if let room {
            let clause = " · " + RoomElsewhere.clause(room)
            if (body + clause).count < endedBodyLimit {
                body += clause
            } else {
                // The name gives way before the reading does. The title already names the project, and a session with
                // no name of its own is called by its 36-character id (`ProcessMonitor`), which with the ending and the
                // length left the clause no room: it would have been dropped from most notices it was written for.
                let rest = parts.dropFirst().joined(separator: " · ")
                let room = endedBodyLimit - 1 - clause.count - rest.count - " · ".count
                if room >= endedNameMinimum, session.name.count > room {
                    body = String(session.name.prefix(room - 1)) + "… · " + rest + clause
                }
            }
        }
        return LiveNotice(id: "\(LiveNotice.idPrefix)finished|\(session.watchKey)|\(key)", kind: .finished, sessionID: session.watchKey,
                          title: title, body: body)
    }

    /// The length an ended notice's body stays under when it carries the room clause (HANDOFF_PLAN T100, acceptance).
    static let endedBodyLimit = 160
    /// The fewest characters of a session's name a notice keeps when it shortens one to make room for the clause.
    static let endedNameMinimum = 12

    /// The session a live notice is about, from its id: `live|<kind>|<watch key>|<key>`. A session id can itself
    /// carry `|`, so the first two parts and the last are stripped and the middle kept whole.
    static func sessionID(ofNotice id: String) -> String? {
        guard id.hasPrefix(LiveNotice.idPrefix) else { return nil }
        let parts = id.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 4 else { return nil }
        return parts[2..<(parts.count - 1)].joined(separator: "|")
    }
}

extension LiveWatch {
    /// The length of the turn a ready session last ran, where this watch saw it whole — what a Claude Code card
    /// prints as "last turn 14 min", since Claude's session file records no such number. A lower bound is not
    /// offered: a card states a duration, and "at least" belongs in a sentence.
    func watchedTurnLength(of watchKey: String) -> TimeInterval? {
        guard let entry = entries[watchKey], entry.phase == .ready, !entry.ranForIsLowerBound else { return nil }
        return entry.ranFor
    }

    /// When the stretch of work a session is now running began, as far as this watch saw.
    func workingSince(of watchKey: String) -> Date? {
        guard let entry = entries[watchKey], entry.phase == .working else { return nil }
        return entry.turnStartedAt
    }

    /// Whether the wait a session now shows began while a turn was running, as far as this watch saw.
    func waitStoppedWork(of watchKey: String) -> Bool? {
        guard let entry = entries[watchKey], entry.phase == .waiting else { return nil }
        return entry.waitStoppedWork
    }
}
