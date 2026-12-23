import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Herdway

// T81 and T82 (docs/LIVE_PLAN.md): what a live session is doing, read from the agent's own record of it, and the
// two notices that follow. Every fixture below is written the way the agent writes the file — Claude Code's session
// file as the 2.1.287 binary fills it, a Codex rollout as CLI 0.155–0.160 appended to it on this Mac.

private let noon = Date(timeIntervalSince1970: 1_791_128_400)   // 2026-10-04 12:00:00 UTC

private func live(_ agent: AgentKind = .claude, id: String = "s1", name: String = "Investigate dashboard layout shift",
                  cwd: String = "/Users/ana/code/atlas-web", pid: Int32? = 4242, turn: LiveTurn?,
                  lastActivity: Date? = nil) -> LiveSession {
    LiveSession(agent: agent, sessionId: id, pid: pid, name: name, cwd: cwd, status: "running", startedAt: nil, version: nil,
                transcriptPath: nil, contextTokens: nil, contextWindow: 200_000, usage: nil, costEstimate: nil,
                lastActivity: lastActivity, model: nil, isProcessAlive: true, turn: turn)
}

private func turn(_ phase: LiveTurn.Phase, ago seconds: TimeInterval? = nil, waitingFor: String? = nil,
                  ranFor: TimeInterval? = nil, interrupted: Bool = false, id: String? = nil, at now: Date = noon) -> LiveTurn {
    LiveTurn(phase: phase, since: seconds.map { now.addingTimeInterval(-$0) }, waitingFor: waitingFor, ranFor: ranFor,
             interrupted: interrupted, turnID: id)
}

// MARK: - Claude Code's session file

@Suite struct ClaudeTurnTests {
    /// The three words the binary maps the SDK's states to (`yA`), and the interactive app's fourth.
    @Test func everyStatusClaudeWritesIsAState() {
        let stamp = noon.addingTimeInterval(-90).timeIntervalSince1970 * 1000
        #expect(LiveTurn.claude(status: "busy", waitingFor: nil, statusUpdatedAtMs: stamp, now: noon)
                == LiveTurn(phase: .working, since: noon.addingTimeInterval(-90)))
        #expect(LiveTurn.claude(status: "waiting", waitingFor: "permission prompt", statusUpdatedAtMs: stamp, now: noon)
                == LiveTurn(phase: .waiting, since: noon.addingTimeInterval(-90), waitingFor: "permission prompt"))
        #expect(LiveTurn.claude(status: "idle", waitingFor: nil, statusUpdatedAtMs: stamp, now: noon)?.phase == .ready)
        // Idle with a shell still running is just as much the person's turn.
        #expect(LiveTurn.claude(status: "shell", waitingFor: nil, statusUpdatedAtMs: stamp, now: noon)?.phase == .ready)
    }

    /// A word this build has never seen is no state: the session is then "running", which is true.
    @Test func anUnknownOrMissingStatusIsNoStateAtAll() {
        #expect(LiveTurn.claude(status: "compacting", waitingFor: nil, statusUpdatedAtMs: 1, now: noon) == nil)
        #expect(LiveTurn.claude(status: nil, waitingFor: "permission prompt", statusUpdatedAtMs: 1, now: noon) == nil)
        #expect(LiveTurn.claude(status: "", waitingFor: nil, statusUpdatedAtMs: 1, now: noon) == nil)
    }

    /// The reason belongs to a wait. A stale `waitingFor` left beside `busy` is not carried onto a working session.
    @Test func theReasonIsKeptOnlyWhileWaiting() {
        #expect(LiveTurn.claude(status: "busy", waitingFor: "permission prompt", statusUpdatedAtMs: nil, now: noon)?.waitingFor == nil)
        #expect(LiveTurn.claude(status: "idle", waitingFor: "dialog open", statusUpdatedAtMs: nil, now: noon)?.waitingFor == nil)
        #expect(LiveTurn.claude(status: "waiting", waitingFor: "  ", statusUpdatedAtMs: nil, now: noon)?.waitingFor == nil)
        #expect(LiveTurn.claude(status: "waiting", waitingFor: " input needed ", statusUpdatedAtMs: nil, now: noon)?.waitingFor == "input needed")
    }

    /// A stamp from a file Herdway does not write: missing, not a number, or later than a clock can drift measures
    /// nothing, and must not print as a negative wait.
    @Test func aStampThatMeasuresNothingIsLeftOut() {
        func since(_ ms: Double?) -> Date? { LiveTurn.claude(status: "busy", waitingFor: nil, statusUpdatedAtMs: ms, now: noon)?.since }
        #expect(since(nil) == nil)
        #expect(since(.nan) == nil)
        #expect(since(.infinity) == nil)
        #expect(since(0) == nil)
        #expect(since(-5) == nil)
        #expect(since(noon.addingTimeInterval(3600).timeIntervalSince1970 * 1000) == nil)
        // Half a minute ahead is two clocks disagreeing, and reads as "now".
        #expect(since(noon.addingTimeInterval(30).timeIntervalSince1970 * 1000) == noon)
        #expect(since(noon.addingTimeInterval(-7).timeIntervalSince1970 * 1000) == noon.addingTimeInterval(-7))
    }
}

// MARK: - Codex's rollout

@Suite(.sandboxedWrites) struct CodexTurnTests {
    private func started(_ id: String, root: String? = nil, at seconds: Int = 1_791_125_569) -> String {
        #"{"timestamp":"2026-10-04T14:52:49.599Z","type":"event_msg","payload":{"type":"task_started","turn_id":"\#(id)","root_turn_id":"\#(root ?? id)","started_at":\#(seconds),"model_context_window":258400,"collaboration_mode_kind":"default"}}"#
    }
    private func completed(_ id: String, started: Int = 1_791_125_569, durationMs: Int = 146_022) -> String {
        #"{"timestamp":"2026-10-04T14:55:15.598Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"\#(id)","last_agent_message":"Done.","started_at":\#(started),"completed_at":\#(started + durationMs / 1000),"duration_ms":\#(durationMs),"time_to_first_token_ms":3099}}"#
    }
    private func aborted(_ id: String, started: Int = 1_790_815_461, durationMs: Int = 1_376_562) -> String {
        #"{"timestamp":"2026-10-01T01:07:18.338Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"\#(id)","reason":"interrupted","started_at":\#(started),"completed_at":\#(started + durationMs / 1000),"duration_ms":\#(durationMs)}}"#
    }
    private let counter = #"{"timestamp":"2026-10-04T14:53:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":1200}}}}"#
    private func data(_ lines: [String]) -> Data { Data((lines.joined(separator: "\n") + "\n").utf8) }

    @Test func aTurnThatStartedAndHasNotEndedIsWorking() {
        let turn = CodexSessions.liveTurn(in: data([started("t1"), counter, counter]))
        #expect(turn == LiveTurn(phase: .working, since: Date(timeIntervalSince1970: 1_791_125_569), turnID: "t1"))
    }

    @Test func aCompletedTurnIsReadyWithTheLengthCodexRecorded() {
        let turn = CodexSessions.liveTurn(in: data([started("t1"), counter, completed("t1")]))
        #expect(turn?.phase == .ready)
        #expect(turn?.since == Date(timeIntervalSince1970: 1_791_125_569 + 146))
        #expect(turn?.ranFor == 146.022)
        #expect(turn?.interrupted == false)
        #expect(turn?.turnID == "t1")
    }

    @Test func aStoppedTurnIsReadyAndSaysItWasStopped() {
        let turn = CodexSessions.liveTurn(in: data([started("t1"), aborted("t1")]))
        #expect(turn?.phase == .ready)
        #expect(turn?.interrupted == true)
        #expect(turn?.ranFor == 1_376.562)
    }

    /// The shape 48 of 56 nested starts take on this Mac: the root turn opens and is never closed itself; the turns
    /// under it each start and complete. Pairing starts with ends would leave such a thread working forever.
    @Test func theLastEventDecidesWhateverTurnItNames() {
        #expect(CodexSessions.liveTurn(in: data([started("A"), started("B", root: "A"), completed("B")]))?.phase == .ready)
        #expect(CodexSessions.liveTurn(in: data([started("A"), started("B", root: "A"), completed("B"), started("C", root: "A")]))
                == LiveTurn(phase: .working, since: Date(timeIntervalSince1970: 1_791_125_569), turnID: "C"))
        #expect(CodexSessions.liveTurn(in: data([started("A"), completed("A"), started("B")]))?.phase == .working)
    }

    @Test func recordsWithNoTurnEventSayNothing() {
        #expect(CodexSessions.liveTurn(in: data([counter, counter])) == nil)
        #expect(CodexSessions.liveTurn(in: Data()) == nil)
    }

    /// A message that quotes the words is not an event: the record's type and the payload's type both have to say so.
    @Test func aRecordThatOnlyMentionsAnEventIsNotOne() {
        let quoting = #"{"timestamp":"2026-10-04T14:56:00.000Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"the rollout has \"task_started\" and \"task_complete\" records"}]}}"#
        let wrongFamily = #"{"timestamp":"2026-10-04T14:56:00.000Z","type":"response_item","payload":{"type":"task_started","turn_id":"x"}}"#
        #expect(CodexSessions.liveTurn(in: data([started("t1"), completed("t1"), quoting, wrongFamily]))?.phase == .ready)
    }

    /// An older build's event without `started_at`: the record's own stamp is the time.
    @Test func theRecordsOwnStampIsTheFallbackClock() {
        let bare = #"{"timestamp":"2026-10-04T14:52:49.599Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}"#
        let since = CodexSessions.liveTurn(in: data([bare]))?.since
        #expect(since.map { abs($0.timeIntervalSince1970 - 1_791_125_569.599) < 0.01 } == true)
    }

    // MARK: Following a rollout

    private func rollout(_ name: String, _ lines: [String]) throws -> URL {
        let url = TestSandbox.tempDirectory("codex-turn").appending(path: "\(name).jsonl")
        try data(lines).write(to: url)
        return url
    }
    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }
    /// About `bytes` of whole records that are not turn events — what a long turn writes after it starts.
    private func filler(_ bytes: Int) -> [String] {
        let line = #"{"timestamp":"2026-10-04T14:53:00.000Z","type":"response_item","payload":{"type":"custom_tool_call_output","output":"\#(String(repeating: "x", count: 900))"}}"#
        return Array(repeating: line, count: bytes / line.utf8.count + 1)
    }

    /// A turn ten minutes in has written megabytes since its start; the event that says it is working is nowhere
    /// near the end of the file. A 256 KB tail would find nothing.
    @Test func aTurnThatStartedFarBackIsFoundOnTheFirstMeeting() throws {
        let url = try rollout("far-back", [started("t1")] + filler(700 * 1024))
        #expect(JSONL.tail(of: url, bytes: 256 * 1024).flatMap(CodexSessions.liveTurn(in:)) == nil)
        let cursor = try #require(CodexSessions.followTurn(rollout: url, from: nil))
        #expect(cursor.turn?.phase == .working)
        #expect(cursor.turn?.turnID == "t1")
        #expect(cursor.offset == UInt64(FS.fileSize(url)))
    }

    /// Once met, only what was written since is read — and a state with no newer event is kept, not forgotten.
    @Test func laterSamplesReadOnlyWhatWasAppended() throws {
        let url = try rollout("follow", [started("t1"), counter])
        var cursor = try #require(CodexSessions.followTurn(rollout: url, from: nil))
        #expect(cursor.turn?.phase == .working)
        // Nothing new: the same cursor back.
        #expect(CodexSessions.followTurn(rollout: url, from: cursor) == cursor)
        try append(filler(4_096).joined(separator: "\n") + "\n", to: url)
        cursor = try #require(CodexSessions.followTurn(rollout: url, from: cursor))
        #expect(cursor.turn?.phase == .working)
        #expect(cursor.offset == UInt64(FS.fileSize(url)))
        try append(completed("t1") + "\n", to: url)
        cursor = try #require(CodexSessions.followTurn(rollout: url, from: cursor))
        #expect(cursor.turn?.phase == .ready)
        #expect(cursor.turn?.ranFor == 146.022)
        try append(started("t2") + "\n", to: url)
        #expect(CodexSessions.followTurn(rollout: url, from: cursor)?.turn?.turnID == "t2")
    }

    /// A record still being written — bytes after the last newline — is left for the next sample, not half-read.
    @Test func aRecordBeingWrittenWaitsForItsNewline() throws {
        let url = try rollout("partial", [started("t1")])
        var cursor = try #require(CodexSessions.followTurn(rollout: url, from: nil))
        let whole = completed("t1")
        let cut = whole.index(whole.startIndex, offsetBy: 60)
        try append(String(whole[..<cut]), to: url)
        let mid = try #require(CodexSessions.followTurn(rollout: url, from: cursor))
        #expect(mid.turn?.phase == .working)
        #expect(mid.offset == cursor.offset)
        try append(String(whole[cut...]) + "\n", to: url)
        cursor = try #require(CodexSessions.followTurn(rollout: url, from: mid))
        #expect(cursor.turn?.phase == .ready)
    }

    /// A file shorter than where the reading stood was replaced: it is met again rather than read from an offset
    /// that no longer means anything.
    @Test func aReplacedFileIsMetAgain() throws {
        let url = try rollout("replaced", [started("t1")] + filler(8_192) + [completed("t1")])
        let cursor = try #require(CodexSessions.followTurn(rollout: url, from: nil))
        #expect(cursor.turn?.phase == .ready)
        try data([started("t9")]).write(to: url)
        let again = try #require(CodexSessions.followTurn(rollout: url, from: cursor))
        #expect(again.turn == LiveTurn(phase: .working, since: Date(timeIntervalSince1970: 1_791_125_569), turnID: "t9"))
    }

    @Test func anEqualLengthReplacementDoesNotKeepTheOldTurn() throws {
        let original = data([started("t1")])
        let replacement = data([started("t9")])
        #expect(original.count == replacement.count)
        let url = try rollout("same-length-replacement", [started("t1")])
        let cursor = try #require(CodexSessions.followTurn(rollout: url, from: nil))

        try replacement.write(to: url, options: .atomic)
        let again = try #require(CodexSessions.followTurn(rollout: url, from: cursor))
        #expect(again.turn?.turnID == "t9")
        #expect(again.offset == UInt64(replacement.count))
    }

    @Test func aLongerReplacementIsReadFromItsOwnBeginning() throws {
        let url = try rollout("longer-replacement", [started("t1")])
        let cursor = try #require(CodexSessions.followTurn(rollout: url, from: nil))
        // Its only turn event is before the old offset. Reading just its longer tail would retain t1.
        let replacement = data([started("t9")] + filler(4_096))
        try replacement.write(to: url, options: .atomic)

        let again = try #require(CodexSessions.followTurn(rollout: url, from: cursor))
        #expect(again.turn?.turnID == "t9")
        #expect(again.offset == UInt64(replacement.count))
        try append(completed("t9") + "\n", to: url)
        let ended = try #require(CodexSessions.followTurn(rollout: url, from: again))
        #expect(ended.turn?.phase == .ready && ended.turn?.turnID == "t9")
    }

    /// A refused read says nothing about the turns, and says so: nil is "not read", which the caller must be able
    /// to tell from "nothing new" — the old cursor back — or it files the old state under the file's new stamp.
    @Test func aFileThatCannotBeOpenedIsNotRead() throws {
        let gone = TestSandbox.tempDirectory("codex-turn").appending(path: "missing.jsonl")
        #expect(CodexSessions.followTurn(rollout: gone, from: nil) == nil)
        let held = CodexTurnCursor(offset: 10, turn: LiveTurn(phase: .working, since: nil, turnID: "t1"))
        #expect(CodexSessions.followTurn(rollout: gone, from: held) == nil)
    }

    /// An end is not always a finish: `task_complete` carries `error` when the turn completed unsuccessfully, and
    /// an abort that was not the person's own carries its reason. The kind is kept; the message, free text, is not.
    @Test func aTurnThatEndedOnAnErrorSaysWhichKind() {
        let failed = #"{"timestamp":"2026-10-04T14:55:15.598Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","started_at":1791125569,"completed_at":1791125715,"duration_ms":146022,"error":{"codex_error_info":"usage_limit_exceeded","message":"You've hit your usage limit."}}}"#
        let turn = CodexSessions.liveTurn(in: data([started("t1"), failed]))
        #expect(turn?.phase == .ready)
        #expect(turn?.problem == "usage_limit_exceeded")
        #expect(turn?.interrupted == false)
        // A null error is no error, and a completed turn without the key finished.
        let clean = #"{"timestamp":"2026-10-04T14:55:15.598Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","duration_ms":1000,"error":null}}"#
        #expect(CodexSessions.liveTurn(in: data([clean]))?.problem == nil)
        #expect(CodexSessions.liveTurn(in: data([completed("t1")]))?.problem == nil)
        // An error with no kind is still an error.
        let bare = #"{"timestamp":"2026-10-04T14:55:15.598Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","error":{"message":"x"}}}"#
        #expect(CodexSessions.liveTurn(in: data([bare]))?.problem == "error")
        // A variant that carries data is a one-key object, and its key is the word — the one the thread's row files it
        // under; a bare string is free text, and only "an error" is said of it.
        let object = #"{"timestamp":"2026-10-04T14:55:15.598Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","error":{"codex_error_info":{"http_connection_failed":{"http_status_code":null}},"message":"x"}}}"#
        #expect(CodexSessions.liveTurn(in: data([object]))?.problem == "http_connection_failed")
        #expect(LiveStateCopy.ending("http_connection_failed") == "turn ended: could not connect")
        let text = #"{"timestamp":"2026-10-04T14:55:15.598Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","error":"stream disconnected before completion"}}"#
        #expect(CodexSessions.liveTurn(in: data([text]))?.problem == "error")
    }

    @Test func anAbortThatWasNotThePersonsIsAProblemNotAStop() {
        func abortedFor(_ reason: String?) -> LiveTurn? {
            let field = reason.map { #","reason":"\#($0)""# } ?? ""
            return CodexSessions.liveTurn(in: data([#"{"timestamp":"2026-10-01T01:07:18.338Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"t1"\#(field)}}"#]))
        }
        #expect(abortedFor("interrupted")?.interrupted == true)
        #expect(abortedFor("interrupted")?.problem == nil)
        #expect(abortedFor(nil)?.interrupted == true)
        #expect(abortedFor("budget_limited")?.interrupted == false)
        #expect(abortedFor("budget_limited")?.problem == "budget_limited")
        #expect(abortedFor("replaced")?.problem == "replaced")
    }

    @Test func aRolloutWithNoTurnEventsAtAllHasNoState() throws {
        let url = try rollout("old-writer", [counter, counter, counter])
        let cursor = try #require(CodexSessions.followTurn(rollout: url, from: nil))
        #expect(cursor.turn == nil)
        #expect(cursor.offset == UInt64(FS.fileSize(url)))
    }
}

// MARK: - The sampler

@Suite(.sandboxedWrites) struct LiveTurnSamplingTests {
    private func claude(status: [String: Any], transcript lines: [String] = []) throws -> ProcessMonitor {
        let root = TestSandbox.tempDirectory("live-turn-claude")
        let home = root.appending(path: "claude")
        let sessions = home.appending(path: "sessions")
        let project = home.appending(path: "projects/\(ClaudeConfig.projectDirectoryName(for: root.path))")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        var file: [String: Any] = ["pid": 424_242, "sessionId": "live", "cwd": root.path, "name": "Fix the flaky test"]
        file.merge(status) { $1 }
        try JSONSerialization.data(withJSONObject: file).write(to: sessions.appending(path: "424242.json"))
        if !lines.isEmpty { try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: project.appending(path: "live.jsonl")) }
        let row = ProcessMonitor.PSRow(pid: 424_242, ppid: 1, cpu: 0, rss: 1024, elapsed: 3600, args: "claude")
        return ProcessMonitor(rows: { _ in [row] }, claudeHome: home, codexHome: root.appending(path: "codex"))
    }

    @Test func aClaudeSessionCarriesTheStateItsFileHolds() async throws {
        let stamp = Date().addingTimeInterval(-45).timeIntervalSince1970 * 1000
        let monitor = try claude(status: ["status": "waiting", "waitingFor": "permission prompt", "statusUpdatedAt": stamp])
        let session = try #require(await monitor.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first)
        guard case .waiting(let reason, let since) = session.state else { Issue.record("not waiting: \(session.state)"); return }
        #expect(reason == "permission prompt")
        #expect(since.map { abs($0.timeIntervalSince1970 * 1000 - stamp) < 1 } == true)
        // The file's own word is still there for anything that read it before.
        #expect(session.status == "waiting")
    }

    @Test func aClaudeSessionWithNoStatusIsRunningAndNothingMore() async throws {
        let monitor = try claude(status: [:])
        let session = try #require(await monitor.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first)
        #expect(session.turn == nil)
        #expect(session.state == .running(lastActivity: nil))
    }

    private let assistant = #"{"type":"assistant","requestId":"r1","message":{"model":"claude-opus-5","usage":{"input_tokens":500,"cache_read_input_tokens":12000,"output_tokens":100}}}"#
    private let interruption = #"{"type":"user","interruptedMessageId":"m1","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}"#
    private let bookkeeping = [#"{"type":"cost-state","total":1.2}"#, #"{"type":"last-prompt","prompt":"x"}"#]

    /// The session file says `idle` for a finished turn and a stopped one alike; the transcript tells them apart.
    @Test func aReadyClaudeSessionKnowsWhenItsPersonStoppedTheTurn() async throws {
        let stopped = try claude(status: ["status": "idle"], transcript: [assistant, interruption] + bookkeeping)
        #expect(try #require(await stopped.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first).turn?.interrupted == true)
        // An interruption three turns back says nothing about the turn that just ended.
        let finished = try claude(status: ["status": "idle"], transcript: [interruption, assistant] + bookkeeping)
        #expect(try #require(await finished.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first).turn?.interrupted == false)
        // And it is a fact about a ready session only: a new turn is already running over the old marker.
        let working = try claude(status: ["status": "busy"], transcript: [assistant, interruption])
        #expect(try #require(await working.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first).turn?.interrupted == false)
    }

    private let apiError = #"{"type":"assistant","isApiErrorMessage":true,"error":"server_error","message":{"model":"<synthetic>","usage":{"input_tokens":0,"output_tokens":0}}}"#
    private let turnDuration = #"{"type":"system","subtype":"turn_duration","durationMs":90000}"#

    /// A turn that died on an API error ends on a record Claude marks as one; `idle` alone would call it finished.
    @Test func aReadyClaudeSessionKnowsWhenItsTurnEndedOnAnError() async throws {
        let failed = try claude(status: ["status": "idle"], transcript: [assistant, apiError, turnDuration] + bookkeeping)
        let session = try #require(await failed.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first)
        #expect(session.turn?.problem == "server_error")
        #expect(session.turn?.interrupted == false)
        #expect(session.state == .ready(since: nil, ranFor: nil, interrupted: false, problem: "server_error"))
        // An error three turns back says nothing about the turn that just ended, and a working session has none.
        let recovered = try claude(status: ["status": "idle"], transcript: [apiError, assistant])
        #expect(try #require(await recovered.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first).turn?.problem == nil)
        let working = try claude(status: ["status": "busy"], transcript: [assistant, apiError])
        #expect(try #require(await working.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first).turn?.problem == nil)
        #expect(ProcessMonitor.conversationEnd(Data((#"{"type":"assistant","isApiErrorMessage":true,"message":{}}"# + "\n").utf8)).problem == "error")
    }

    @Test func theEndOfATranscriptIsReadFromItsLastConversationRecord() {
        func ends(_ lines: [String]) -> Bool { ProcessMonitor.endsInterrupted(Data((lines.joined(separator: "\n") + "\n").utf8)) }
        #expect(ends([assistant, interruption]))
        #expect(ends([assistant, interruption] + bookkeeping))
        #expect(!ends([interruption, assistant]))
        #expect(!ends(bookkeeping))
        #expect(!ends([]))
        // Quoting the marker in an ordinary prompt is not an interruption, as the indexed ending also says.
        #expect(!ends([#"{"type":"user","message":{"role":"user","content":"why does it print [Request interrupted by user] here?"}}"#]))
    }

    private func codex(_ lines: [String]) throws -> (monitor: ProcessMonitor, index: SessionIndex, rollout: URL) {
        let root = TestSandbox.tempDirectory("live-turn-codex")
        let home = root.appending(path: "codex")
        let locks = home.appending(path: "thread-writer-locks")
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        let id = String(repeating: "b", count: 32)
        let lock = locks.appending(path: "\(id).lock")
        try "".write(to: lock, atomically: true, encoding: .utf8)
        // The thread was opened before its turn began, as a real one is: the fixture's turn started at 14:52:49Z.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_791_125_000)], ofItemAtPath: lock.path)
        let rollout = home.appending(path: "rollout.jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: rollout)
        var index = SessionIndex()
        index.sessions = [SessionRecord(agent: .codex, sessionId: id, projectPath: "/p/orbit-cli", title: "Device flow",
                                        firstPrompt: "", startedAt: nil, endedAt: nil, models: [], usage: TokenUsage(),
                                        costEstimate: nil, turns: 0, userMessages: 0, toolCalls: [:], toolResultChars: [:],
                                        skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                                        lastContextTokens: nil, contextWindow: nil, transcriptPath: rollout.path,
                                        transcriptBytes: FS.fileSize(rollout), cliVersion: nil, gitBranch: nil, isSubagent: false,
                                        source: nil, resumeCommand: nil)]
        return (ProcessMonitor(rows: { _ in [] }, claudeHome: root.appending(path: "claude"), codexHome: home), index, rollout)
    }

    @Test func aCodexThreadCarriesTheTurnItsRolloutHolds() async throws {
        let start = #"{"timestamp":"2026-10-04T14:52:49.599Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1","started_at":1791125569}}"#
        let end = #"{"timestamp":"2026-10-04T14:55:15.598Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","started_at":1791125569,"completed_at":1791125715,"duration_ms":146022}}"#
        let fixture = try codex([start])
        var session = try #require(await fixture.monitor.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first)
        #expect(session.state == .working(since: Date(timeIntervalSince1970: 1_791_125_569)))
        #expect(session.status == "busy")
        // The turn ends: the same monitor follows the file forward. A newer modification time, as a real append gives.
        let handle = try FileHandle(forWritingTo: fixture.rollout)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((end + "\n").utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: fixture.rollout.path)
        session = try #require(await fixture.monitor.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first)
        #expect(session.state == .ready(since: Date(timeIntervalSince1970: 1_791_125_715), ranFor: 146.022, interrupted: false))
        #expect(session.status == "idle")
    }

    @Test func aReplacementWithTheSameSizeAndModificationTimeIsSampledAgain() async throws {
        let start = #"{"timestamp":"2026-10-04T14:52:49.599Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1","started_at":1791125569}}"#
        let fixture = try codex([start])
        let modified = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: fixture.rollout.path)
        let first = try #require(await fixture.monitor.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first)
        #expect(first.turn?.turnID == "t1")

        let replacement = start.replacingOccurrences(of: "t1", with: "t9") + "\n"
        #expect(replacement.utf8.count == FS.fileSize(fixture.rollout))
        try Data(replacement.utf8).write(to: fixture.rollout, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: fixture.rollout.path)
        #expect(FS.modificationDate(fixture.rollout) == modified)

        let replaced = try #require(await fixture.monitor.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first)
        #expect(replaced.turn?.turnID == "t9")
    }

    /// A Codex that was killed mid-turn leaves `task_started` as its rollout's last word. Reopened days later, that
    /// turn is not the one running: it began before this writer opened the thread.
    @Test func aTurnThatStartedBeforeTheThreadWasOpenedIsNotRunning() async throws {
        let start = #"{"timestamp":"2026-10-04T14:52:49.599Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1","started_at":1791125569}}"#
        let fixture = try codex([start])
        // The lock is newer than the start: the thread was opened after the turn began.
        let lock = fixture.rollout.deletingLastPathComponent().appending(path: "thread-writer-locks/\(String(repeating: "b", count: 32)).lock")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_791_125_569 + 3_600)], ofItemAtPath: lock.path)
        let session = try #require(await fixture.monitor.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first)
        #expect(session.turn == nil)
        if case .running = session.state {} else { Issue.record("expected running, got \(session.state)") }
        // A start within the same second as the open is this writer's: `started_at` is in whole seconds.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_791_125_569.8)], ofItemAtPath: lock.path)
        let fresh = ProcessMonitor(rows: { _ in [] }, claudeHome: fixture.rollout.deletingLastPathComponent().appending(path: "none"),
                                   codexHome: fixture.rollout.deletingLastPathComponent())
        #expect(try #require(await fresh.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first).turn?.phase == .working)
    }

    /// A read that fails says nothing: what was known stays known, and the next sample looks again — it is not
    /// filed under the file's new stamp and left there.
    @Test func aRolloutThatCannotBeReadKeepsItsStateAndIsReadAgain() async throws {
        let start = #"{"timestamp":"2026-10-04T14:52:49.599Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1","started_at":1791125569}}"#
        let end = #"{"timestamp":"2026-10-04T14:55:15.598Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","completed_at":1791125715,"duration_ms":146022}}"#
        let fixture = try codex([start])
        #expect(try #require(await fixture.monitor.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first).turn?.phase == .working)
        let handle = try FileHandle(forWritingTo: fixture.rollout)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((end + "\n").utf8))
        try handle.close()
        let stamp = Date().addingTimeInterval(5)
        try FileManager.default.setAttributes([.modificationDate: stamp, .posixPermissions: 0o000], ofItemAtPath: fixture.rollout.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.rollout.path) }
        // Refused: still working, as last read.
        #expect(try #require(await fixture.monitor.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first).turn?.phase == .working)
        // Readable again with the same modification time: the end is found, not skipped as "unchanged".
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.rollout.path)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: fixture.rollout.path)
        #expect(try #require(await fixture.monitor.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first).turn?.phase == .ready)
    }

    /// A thread started since the last scan has no record in the index. Its rollout is found by its id, in the
    /// folder of the day it was opened, and its first record says where it runs and whether it was spawned.
    @Test func aThreadTheIndexHasNotMetIsFoundByItsRollout() async throws {
        let root = TestSandbox.tempDirectory("live-turn-unindexed")
        let home = root.appending(path: "codex")
        let locks = home.appending(path: "thread-writer-locks")
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        let id = "01a10767-0a71-7e92-aa17-3596927f25d8"
        try "".write(to: locks.appending(path: "\(id).lock"), atomically: true, encoding: .utf8)
        let now = Date()
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: now)
        let folder = home.appending(path: String(format: "sessions/%04d/%02d/%02d", parts.year!, parts.month!, parts.day!))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let started = Int(now.timeIntervalSince1970) + 1
        let lines = [#"{"timestamp":"2026-10-04T14:52:35.000Z","type":"session_meta","payload":{"id":"\#(id)","cwd":"/Users/ana/code/orbit-cli","cli_version":"0.160.0"}}"#,
                     #"{"timestamp":"2026-10-04T14:52:49.599Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1","started_at":\#(started)}}"#]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: folder.appending(path: "rollout-2026-10-04T10-52-35-\(id).jsonl"))
        // Another thread's rollout in the same folder is not this thread's.
        try Data("{}\n".utf8).write(to: folder.appending(path: "rollout-2026-10-04T10-00-00-\(String(repeating: "c", count: 36)).jsonl"))
        let monitor = ProcessMonitor(rows: { _ in [] }, claudeHome: root.appending(path: "claude"), codexHome: home)
        let session = try #require(await monitor.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first)
        #expect(session.turn?.phase == .working)
        #expect(session.cwd == "/Users/ana/code/orbit-cli")
        #expect(session.shortName == "Untitled conversation")
        #expect(session.projectAssociation?.location == .unknown, "an unindexed working folder is not confirmed project membership")
        #expect(session.spawned == false)
        #expect(session.transcriptPath?.hasSuffix("-\(id).jsonl") == true)
        // The lookup itself: yesterday's folder is a neighbour; a thread with no rollout anywhere is not found.
        #expect(ProcessMonitor.findRollout(threadID: id, opened: now.addingTimeInterval(86_400), home: home)?.cwd == "/Users/ana/code/orbit-cli")
        // Further off it is not looked for — for an id that carries no date. A UUIDv7 is also looked for on its
        // own day (`aResumedThreadsRolloutIsFoundByItsIDsDay`).
        #expect(ProcessMonitor.findRollout(threadID: String(repeating: "c", count: 36), opened: now.addingTimeInterval(3 * 86_400), home: home) == nil)
        #expect(ProcessMonitor.findRollout(threadID: "nope", opened: now, home: home) == nil)
    }

    @Test func aSpawnedThreadsFirstRecordSaysSo() throws {
        let root = TestSandbox.tempDirectory("live-turn-spawned")
        let now = Date()
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: now)
        let folder = root.appending(path: String(format: "sessions/%04d/%02d/%02d", parts.year!, parts.month!, parts.day!))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func found(_ meta: String, id: String) throws -> ProcessMonitor.FoundRollout? {
            try Data((#"{"type":"session_meta","payload":{"cwd":"/p""# + meta + "}}\n").utf8).write(to: folder.appending(path: "rollout-x-\(id).jsonl"))
            return ProcessMonitor.findRollout(threadID: id, opened: now, home: root)
        }
        #expect(try found("", id: "plain")?.spawned == false)
        #expect(try found(#","parent_thread_id":"abc""#, id: "child")?.spawned == true)
        #expect(try found(#","thread_source":"subagent""#, id: "source")?.spawned == true)
        #expect(try found(#","source":{"subagent":{"depth":1}}"#, id: "nested")?.spawned == true)
        #expect(try found(#","source":"cli","thread_source":"user""#, id: "user")?.spawned == false)
    }

    /// Codex removes a lock file only when its writer closes cleanly; a process that was killed leaves the lock, and
    /// `task_started` as the rollout's last word. With no process holding the lock, sample after sample, that turn
    /// is not running — while one unknown holder, which a busy Mac produces now and then, changes nothing.
    @Test func aThreadNoProcessHoldsIsNotWorking() async throws {
        let start = #"{"timestamp":"2026-10-04T14:52:49.599Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1","started_at":1791125569}}"#
        let fixture = try codex([start])
        for sample in 1..<ProcessMonitor.unheldLimit {
            let session = try #require(await fixture.monitor.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first)
            #expect(session.turn?.phase == .working, "withheld at sample \(sample)")
        }
        let abandoned = try #require(await fixture.monitor.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first)
        #expect(abandoned.turn == nil)
        if case .running = abandoned.state {} else { Issue.record("expected running, got \(abandoned.state)") }

        // The same thread with a process holding its lock stays working, however many samples pass.
        let id = String(repeating: "b", count: 32)
        let row = ProcessMonitor.PSRow(pid: 777, ppid: 1, cpu: 0, rss: 1024, elapsed: 60, args: "codex")
        let held = ProcessMonitor(rows: { _ in [row] }, claudeHome: fixture.rollout.deletingLastPathComponent().appending(path: "none"),
                                  codexHome: fixture.rollout.deletingLastPathComponent(), lockHolders: { _, _ in [id: 777] })
        for _ in 0..<(ProcessMonitor.unheldLimit + 3) {
            let session = try #require(await held.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first)
            #expect(session.turn?.phase == .working)
            #expect(session.pid == 777)
        }
    }

    /// "Last wrote" is the rollout's clock. The lock's is when the thread was opened — Codex never writes to it —
    /// so a thread with no rollout to ask says nothing about when it last wrote.
    @Test func lastWroteIsTheRolloutsClockOrNothing() async throws {
        let fixture = try codex([#"{"timestamp":"2026-10-04T14:53:00.000Z","type":"event_msg","payload":{"type":"token_count","info":null}}"#])
        let withRollout = try #require(await fixture.monitor.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first)
        #expect(withRollout.lastActivity == FS.modificationDate(fixture.rollout))
        // The same lock, just taken, with no record and no rollout anywhere: a thread opened and not yet written to.
        let lock = fixture.rollout.deletingLastPathComponent().appending(path: "thread-writer-locks/\(String(repeating: "b", count: 32)).lock")
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: lock.path)
        let bare = try #require(await fixture.monitor.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first)
        #expect(bare.lastActivity == nil)
        #expect(LiveStateCopy.line(bare.state, now: Date()) == "Running")
    }

    /// A rollout from a Codex that wrote no turn events has no turn state, and keeps the older word.
    @Test func aCodexThreadWithNoTurnEventsIsRunning() async throws {
        let fixture = try codex([#"{"timestamp":"2026-10-04T14:53:00.000Z","type":"event_msg","payload":{"type":"token_count","info":null}}"#])
        let session = try #require(await fixture.monitor.sample(inventory: Inventory(), sessions: fixture.index).liveSessions.first)
        #expect(session.turn == nil)
        if case .running = session.state {} else { Issue.record("expected running, got \(session.state)") }
        #expect(session.status == "busy")   // written to a moment ago: the two-minute rule, as before
    }
}

// MARK: - States and their words

@Suite struct LiveStateTests {
    @Test func aSessionsStateIsItsAgentsRecordOrRunning() {
        #expect(live(turn: turn(.waiting, ago: 120, waitingFor: "permission prompt")).state
                == .waiting(reason: "permission prompt", since: noon.addingTimeInterval(-120)))
        #expect(live(turn: turn(.working, ago: 360)).state == .working(since: noon.addingTimeInterval(-360)))
        #expect(live(turn: turn(.ready, ago: 180, ranFor: 840)).state
                == .ready(since: noon.addingTimeInterval(-180), ranFor: 840, interrupted: false))
        let wrote = noon.addingTimeInterval(-30)
        #expect(live(.antigravity, turn: nil, lastActivity: wrote).state == .running(lastActivity: wrote))
    }

    /// What needs the person first, then what is working, then the rest — and inside each, the sampler's order, so
    /// a row does not change places between two samples of an unchanged machine.
    @Test func sessionsAreListedByWhatNeedsYou() {
        let sessions = [live(id: "ready-1", turn: turn(.ready)), live(id: "working-1", turn: turn(.working)),
                        live(.antigravity, id: "running", turn: nil), live(id: "waiting", turn: turn(.waiting, waitingFor: "permission prompt")),
                        live(id: "working-2", turn: turn(.working)), live(id: "ready-2", turn: turn(.ready))]
        #expect(sessions.orderedByState.map(\.sessionId) == ["waiting", "working-1", "working-2", "ready-1", "ready-2", "running"])
        #expect(sessions.orderedByState.orderedByState.map(\.sessionId) == sessions.orderedByState.map(\.sessionId))
    }

    /// "dialog open" is Claude Code's word both for a dialog the person opened — `/config`, the resume picker — and
    /// for its own that pause a turn ("Session paused" on a usage limit). The word cannot tell them apart; what was
    /// running when it opened can. On an idle session it is on the card and raises nothing; over running work, as
    /// Herdway watched it, it calls for the person like any other wait.
    @Test func aDialogCallsForYouOnlyWhenItStoppedRunningWork() {
        let idle = live(id: "idle", turn: turn(.waiting, waitingFor: "dialog open"))
        var paused = live(id: "paused", turn: turn(.waiting, waitingFor: "dialog open"))
        paused.waitStoppedWork = true
        var unknown = live(id: "unknown", turn: turn(.waiting, waitingFor: "dialog open"))
        unknown.waitStoppedWork = false
        let asked = live(id: "asked", turn: turn(.waiting, waitingFor: "input needed"))
        let unnamed = live(id: "unnamed", turn: turn(.waiting))
        #expect(idle.state.isWaiting && !idle.callsForYou && !unknown.callsForYou)
        #expect(paused.callsForYou)
        #expect(asked.callsForYou && unnamed.callsForYou)
        #expect([idle, paused, asked, unnamed, live(id: "w", turn: turn(.working))].waitingForYou.map(\.sessionId) == ["paused", "asked", "unnamed"])
        // The flag is about a wait: it makes nothing else call for anyone.
        var working = live(id: "working", turn: turn(.working))
        working.waitStoppedWork = true
        #expect(!working.callsForYou)
    }

    /// A turn the agent recorded a problem for says which, in words a person can act on; a kind this build has
    /// never seen is printed as written, never dropped.
    @Test func aTurnThatEndedOnAProblemSaysSo() {
        #expect(LiveStateCopy.problem("usage_limit_exceeded") == "usage limit reached")
        #expect(LiveStateCopy.problem("server_overloaded") == "server overloaded")
        #expect(LiveStateCopy.problem("server_error") == "server error")
        #expect(LiveStateCopy.problem("budget_limited") == "budget limit reached")
        #expect(LiveStateCopy.problem("other") == "an error")
        #expect(LiveStateCopy.problem("sandbox_denied") == "sandbox denied")
        #expect(LiveStateCopy.ending("other") == "turn ended with an error")
        #expect(LiveStateCopy.ending("usage_limit_exceeded") == "turn ended: usage limit reached")
        #expect(LiveStateCopy.line(.ready(since: noon.addingTimeInterval(-185), ranFor: 845, interrupted: false, problem: "usage_limit_exceeded"), now: noon)
                == "Ready · turn ended: usage limit reached · 3 min · last turn 14 min")
        // The agent's word for why outranks "you stopped it" if a record ever carries both.
        #expect(LiveStateCopy.line(.ready(since: nil, ranFor: nil, interrupted: true, problem: "server_error"), now: noon) == "Ready · turn ended: server error")
        #expect(live(turn: LiveTurn(phase: .ready, since: nil, problem: "other")).state == .ready(since: nil, ranFor: nil, interrupted: false, problem: "other"))
    }

    /// In front of a terminal or the agent's own app, its person is with the session. In front of an editor, or an
    /// app this build does not know, they may not be — and notices are not held back.
    @Test func onlyATerminalOrTheAgentsOwnAppKeepsASessionInView() {
        func host(_ id: String?) -> LiveHostApp { LiveHostApp(pid: 1, name: "x", bundlePath: nil, bundleID: id) }
        for id in ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
                   "com.github.wez.wezterm", "com.openai.codex", "com.anthropic.claudefordesktop"] {
            #expect(host(id).keepsSessionInView, "\(id)")
        }
        for id in ["com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed", "com.apple.dt.Xcode", "com.jetbrains.intellij",
                   "com.apple.TerminalX", "", nil] as [String?] {
            #expect(!host(id).keepsSessionInView, "\(id ?? "nil")")
        }
    }

    @Test func theFourWords() {
        #expect(LiveStateCopy.label(.waiting(reason: nil, since: nil)) == "Waiting for you")
        #expect(LiveStateCopy.label(.working(since: nil)) == "Working")
        #expect(LiveStateCopy.label(.ready(since: nil, ranFor: nil, interrupted: false)) == "Ready")
        #expect(LiveStateCopy.label(.running(lastActivity: nil)) == "Running")
    }

    /// Every word the 2.1.287 binary can write beside `waiting`, and one it cannot.
    @Test func whatClaudeWaitsOnInAFewWords() {
        #expect(LiveStateCopy.reason("permission prompt") == "permission prompt")
        #expect(LiveStateCopy.reason("input needed") == "a question for you")
        #expect(LiveStateCopy.reason("dialog open") == "a dialog is open")
        #expect(LiveStateCopy.reason("sandbox request") == "sandbox request")
        #expect(LiveStateCopy.reason("worker request") == "a sub-agent's request")
        #expect(LiveStateCopy.reason("goal proposal") == "a goal to confirm")
        // A word this build has never seen is printed as written, not dropped and not renamed.
        #expect(LiveStateCopy.reason("plan review") == "plan review")
        #expect(LiveStateCopy.reason(String(repeating: "a", count: 80))?.count == 40)
        #expect(LiveStateCopy.reason(nil) == nil)
        #expect(LiveStateCopy.reason("  ") == nil)
    }

    /// A counter, rounded down: "1 min" is never said at 45 seconds.
    @Test func elapsedTimeReadsAsACounter() {
        #expect(LiveStateCopy.elapsed(0) == "0 s")
        #expect(LiveStateCopy.elapsed(45.9) == "45 s")
        #expect(LiveStateCopy.elapsed(59.99) == "59 s")
        #expect(LiveStateCopy.elapsed(60) == "1 min")
        #expect(LiveStateCopy.elapsed(119) == "1 min")
        #expect(LiveStateCopy.elapsed(3_599) == "59 min")
        #expect(LiveStateCopy.elapsed(3_600) == "1 h")
        #expect(LiveStateCopy.elapsed(4_380) == "1 h 13 min")
        #expect(LiveStateCopy.elapsed(47 * 3_600 + 59 * 60) == "47 h 59 min")
        #expect(LiveStateCopy.elapsed(48 * 3_600) == "2 d")
        #expect(LiveStateCopy.elapsed(-5) == "0 s")
        #expect(LiveStateCopy.elapsed(.infinity) == "—")
        #expect(LiveStateCopy.elapsed(.nan) == "—")
    }

    @Test func theLineForEachState() {
        #expect(LiveStateCopy.line(.waiting(reason: "permission prompt", since: noon.addingTimeInterval(-125)), now: noon)
                == "Waiting for you · permission prompt · 2 min")
        #expect(LiveStateCopy.line(.waiting(reason: nil, since: nil), now: noon) == "Waiting for you")
        #expect(LiveStateCopy.line(.working(since: noon.addingTimeInterval(-370)), now: noon) == "Working · 6 min")
        #expect(LiveStateCopy.line(.working(since: nil), now: noon) == "Working")
        #expect(LiveStateCopy.line(.ready(since: noon.addingTimeInterval(-185), ranFor: 845, interrupted: false), now: noon)
                == "Ready · 3 min · last turn 14 min")
        #expect(LiveStateCopy.line(.ready(since: noon.addingTimeInterval(-185), ranFor: nil, interrupted: false), now: noon) == "Ready · 3 min")
        #expect(LiveStateCopy.line(.ready(since: noon.addingTimeInterval(-40), ranFor: 300, interrupted: true), now: noon)
                == "Ready · turn stopped · 40 s · last turn 5 min")
        // A turn of no length is not a length worth printing.
        #expect(LiveStateCopy.line(.ready(since: nil, ranFor: 0.4, interrupted: false), now: noon) == "Ready")
        #expect(LiveStateCopy.line(.running(lastActivity: nil), now: noon) == "Running")
        #expect(LiveStateCopy.line(.running(lastActivity: noon.addingTimeInterval(-120)), now: noon).hasPrefix("Running · last wrote "))
    }

    /// A stamp a second ahead of the sample's clock is a wait of nothing, not of minus one.
    @Test func aStampAheadOfTheClockNeverPrintsANegativeWait() {
        #expect(LiveStateCopy.line(.working(since: noon.addingTimeInterval(1)), now: noon) == "Working · 0 s")
    }

    @Test func oneSentenceForWhatWaits() {
        #expect(LiveStateCopy.headline(waiting: []) == nil)
        #expect(LiveStateCopy.headline(waiting: ["atlas-web"]) == "atlas-web is waiting for you")
        #expect(LiveStateCopy.headline(waiting: ["atlas-web", "orbit-cli"]) == "2 sessions are waiting for you")
        let sessions = [live(id: "a", turn: turn(.waiting, waitingFor: "permission prompt")), live(id: "b", turn: turn(.working))]
        #expect(LiveStateCopy.headline(sessions) == "atlas-web is waiting for you")
    }

    /// A project's folder where there is one; a session's own name, cut to a line's worth, where there is not.
    @Test func whatASentenceCallsASession() {
        #expect(live(turn: nil).shortName == "atlas-web")
        #expect(live(name: "Short", cwd: "", turn: nil).shortName == "Short")
        let long = live(name: String(repeating: "word ", count: 20), cwd: "", turn: nil).shortName
        #expect(long.count == 36 && long.hasSuffix("…"))
        #expect(live(name: "At the root", cwd: "/", turn: nil).shortName == "At the root")
    }

    @Test func whatVoiceOverReads() {
        let spoken = LiveStateCopy.spoken(live(turn: turn(.waiting, ago: 125, waitingFor: "permission prompt")), now: noon)
        #expect(spoken == "Investigate dashboard layout shift, Claude Code: Waiting for you, permission prompt, 2 min")
    }

    /// The states say what the agent recorded. They do not diagnose it: no "stuck", no "hung", no cause, no
    /// promise about what happens next, no exclamation.
    @Test func theCopyNeverDiagnosesOrPromises() {
        let states: [LiveState] = [.waiting(reason: "permission prompt", since: noon), .waiting(reason: "dialog open", since: nil),
                                   .working(since: noon), .ready(since: noon, ranFor: 900, interrupted: true),
                                   .ready(since: nil, ranFor: nil, interrupted: false), .running(lastActivity: noon)]
        var text = states.map { LiveStateCopy.line($0, now: noon.addingTimeInterval(400)) }
        text += LiveStateCopy.legend.flatMap { [$0.term, $0.meaning] } + [LiveStateCopy.legendLimit]
        text += ["permission prompt", "input needed", "dialog open", "sandbox request", "worker request", "goal proposal"].compactMap(LiveStateCopy.reason)
        for sentence in text {
            let lower = sentence.lowercased()
            for banned in ["stuck", "hung", "frozen", "crashed", "because", "will ", "!", "should"] {
                #expect(!lower.contains(banned), "\"\(sentence)\" says \"\(banned)\"")
            }
        }
        // And the limit is stated where the words are explained.
        #expect(LiveStateCopy.legendLimit.contains("Codex does not write approval prompts"))
        #expect(LiveStateCopy.legend.map(\.term) == ["Waiting for you", "Working", "Ready", "Running"])
    }

    @Test func theSidebarBadgeAndPulseSayWhatWaits() {
        #expect(SidebarView.badgeMeaning(.runtime, count: 3) == "3 agent sessions live now")
        #expect(SidebarView.badgeMeaning(.runtime, count: 3, waiting: 1) == "1 of 3 agent sessions live now is waiting for you")
        #expect(SidebarView.badgeMeaning(.runtime, count: 3, waiting: 2) == "2 of 3 agent sessions live now are waiting for you")
        #expect(WorkspacePulseCard.line(scanning: nil, attention: 4, live: 3, waiting: ["atlas-web"]) == "atlas-web is waiting for you.")
        #expect(WorkspacePulseCard.line(scanning: nil, attention: 4, live: 3, waiting: ["a", "b"]) == "2 sessions are waiting for you.")
        // The scan's own words still come first, and nothing changes when nothing waits.
        #expect(WorkspacePulseCard.line(scanning: "Reading sessions…", attention: 4, live: 3, waiting: ["atlas-web"]) == "Reading sessions…")
        #expect(WorkspacePulseCard.line(scanning: nil, attention: 4, live: 3) == "4 things need you.")
        #expect(WorkspacePulseCard.artwork(scanning: false, attention: 0, waiting: 1) == .inspect)
        #expect(WorkspacePulseCard.artwork(scanning: false, attention: 0) == .welcome)
        #expect(WorkspacePulseCard.destination(waiting: 1, needYou: 4, projects: 2, hasSetup: true).section == .runtime)
        #expect(WorkspacePulseCard.destination(needYou: 4, projects: 2, hasSetup: true).section == .doctor)
        #expect(OverviewGreeting.status(waiting: "atlas-web is waiting for you", runway: "On pace", agentsInUse: nil, liveSessions: 3, needYou: 0)
                == "atlas-web is waiting for you · On pace · 3 sessions live · nothing needs you")
    }
}

// MARK: - T82 · Notices

@Suite struct LiveNotifierTests {
    private let settings = LiveNotifier.Settings()
    private let grace = LiveNotifier.waitGrace
    private let settle = LiveNotifier.settle

    /// One session's phases over time, sampled every two seconds as the app samples: `(seconds from noon, turn)`.
    /// Returns every notice delivered, with the second it was delivered at.
    private func run(_ timeline: [(at: TimeInterval, turn: LiveTurn?)], agent: AgentKind = .claude, until end: TimeInterval,
                     settings: LiveNotifier.Settings? = nil, primedBy baseline: [LiveSession]? = [],
                     step: TimeInterval = 2) -> [(at: TimeInterval, notice: LiveNotice)] {
        var watch = LiveWatch()
        if let baseline { watch = LiveNotifier.decide(baseline, watch: watch, settings: settings ?? self.settings, now: noon.addingTimeInterval(-60)).watch }
        var out: [(TimeInterval, LiveNotice)] = []
        var t: TimeInterval = 0
        while t <= end {
            let current = timeline.last { $0.at <= t }
            let sessions = current.map { [live(agent, turn: $0.turn)] } ?? []
            let decision = LiveNotifier.decide(sessions, watch: watch, settings: settings ?? self.settings, now: noon.addingTimeInterval(t))
            watch = decision.watch
            out += decision.deliver.map { (t, $0) }
            t += step
        }
        return out
    }
    private func at(_ seconds: TimeInterval) -> Date { noon.addingTimeInterval(seconds) }
    private func working(from s: TimeInterval) -> LiveTurn { LiveTurn(phase: .working, since: at(s)) }
    private func waiting(from s: TimeInterval, for reason: String? = "permission prompt") -> LiveTurn { LiveTurn(phase: .waiting, since: at(s), waitingFor: reason) }
    private func ready(from s: TimeInterval, ranFor: TimeInterval? = nil, interrupted: Bool = false, id: String? = nil) -> LiveTurn {
        LiveTurn(phase: .ready, since: at(s), ranFor: ranFor, interrupted: interrupted, turnID: id)
    }

    // MARK: Waiting

    @Test func aWaitIsSaidOnceAfterTheGracePeriod() {
        let said = run([(0, working(from: 0)), (30, waiting(from: 30))], until: 200)
        #expect(said.count == 1)
        #expect(said.first?.notice.kind == .waiting)
        // Not before the grace has passed, and at the first sample after it has.
        #expect(said.first.map { $0.at >= 30 + grace && $0.at < 30 + grace + 2 } == true)
        #expect(said.first?.notice.title == "Claude Code is waiting for you")
        #expect(said.first?.notice.body == "atlas-web — Investigate dashboard layout shift · permission prompt")
    }

    /// Someone at the terminal answers a prompt in seconds; that is nobody's news.
    @Test func aWaitAnsweredInsideTheGraceSaysNothing() {
        #expect(run([(0, working(from: 0)), (30, waiting(from: 30)), (40, working(from: 40))], until: 120).isEmpty)
    }

    @Test func eachNewWaitIsItsOwnNews() {
        let said = run([(0, working(from: 0)), (10, waiting(from: 10)), (60, working(from: 60)), (100, waiting(from: 100))], until: 200)
        #expect(said.map(\.notice.kind) == [.waiting, .waiting])
        #expect(Set(said.map(\.notice.id)).count == 2)
    }

    /// A dialog on a session where nothing was running — one the person opened with a command — is on the card
    /// and nowhere else. The same word over running work is Claude Code's own dialog pausing the turn ("Session
    /// paused" on a usage limit), and that is announced like any other wait.
    @Test func aDialogIsAnnouncedOnlyWhenItStoppedRunningWork() {
        #expect(run([(0, ready(from: 0)), (10, waiting(from: 10, for: "dialog open"))], until: 300).isEmpty)
        let paused = run([(0, working(from: 0)), (10, waiting(from: 10, for: "dialog open"))], until: 300)
        #expect(paused.map(\.notice.kind) == [.waiting])
        #expect(paused.first?.notice.body == "atlas-web — Investigate dashboard layout shift · a dialog is open")
        // After the longer grace, wherever the session's app is: 36 of Claude Code's commands can be opened
        // mid-turn (`/model`, `/usage`…) and write the same word with the turn carrying on behind them. A dialog
        // someone opened is closed long before; one the agent is paused behind is still there.
        #expect(paused.first.map { $0.at >= 10 + LiveNotifier.dialogGrace && $0.at < 10 + LiveNotifier.dialogGrace + 2 } == true)
        #expect(LiveNotifier.dialogGrace > LiveNotifier.waitGrace)
        #expect(run([(0, working(from: 0)), (10, waiting(from: 10, for: "dialog open")), (50, working(from: 50))], until: 300).isEmpty)
        // Met already open, nobody saw what it opened over: not announced.
        #expect(run([(10, waiting(from: 8, for: "dialog open"))], until: 300).isEmpty)
    }

    /// A second prompt straight after the first: answered, work ran and stopped again inside one sample. Claude
    /// stamps the state only when it writes it, so a new stamp under the same state is a new wait.
    @Test func aSecondPromptStraightAfterTheFirstIsItsOwnNews() {
        let said = run([(0, working(from: 0)), (10, waiting(from: 10)), (100, waiting(from: 100))], until: 300)
        #expect(said.map(\.notice.kind) == [.waiting, .waiting])
        #expect(said.last.map { $0.at >= 100 + grace && $0.at < 100 + grace + 2 } == true)
        // And at a slow sample interval, where the round trip through busy is never seen at all.
        let slow = run([(0, working(from: 0)), (10, waiting(from: 10)), (70, waiting(from: 65))], until: 300, step: 30)
        #expect(slow.count == 2)
    }

    /// Closing one's own dialog is not a turn finishing, however long it was open.
    @Test func closingADialogIsNotATurnFinishing() {
        #expect(run([(0, ready(from: 0)), (10, waiting(from: 10, for: "dialog open")), (600, ready(from: 600))], until: 700).isEmpty)
    }

    /// The agent's own question is news even when the sample that would have shown the turn starting was missed.
    @Test func aQuestionAskedStraightFromReadyIsAnnounced() {
        let said = run([(0, ready(from: 0)), (10, waiting(from: 10, for: "input needed"))], until: 100)
        #expect(said.map(\.notice.kind) == [.waiting])
        #expect(said.first?.notice.body.hasSuffix("· a question for you") == true)
    }

    @Test func theSwitchOffSaysNothingAndDoesNotSaveItUp() {
        var off = settings
        off.waiting = false
        // Off throughout: nothing.
        #expect(run([(0, working(from: 0)), (10, waiting(from: 10))], until: 100, settings: off).isEmpty)
        // And a wait that passed its grace with the switch off is not replayed when it is turned on.
        var watch = LiveWatch(entries: [:], primed: true)
        let session = live(turn: waiting(from: 0))
        watch = LiveNotifier.decide([live(turn: working(from: -10))], watch: watch, settings: off, now: at(-5)).watch
        watch = LiveNotifier.decide([session], watch: watch, settings: off, now: at(2)).watch
        watch = LiveNotifier.decide([session], watch: watch, settings: off, now: at(40)).watch
        #expect(LiveNotifier.decide([session], watch: watch, settings: settings, now: at(60)).deliver.isEmpty)
    }

    // MARK: Finished

    @Test func aLongTurnThatEndsIsSaidOnce() {
        let said = run([(0, ready(from: -100)), (10, working(from: 10)), (310, ready(from: 310))], until: 500)
        #expect(said.count == 1)
        #expect(said.first?.notice.kind == .finished)
        #expect(said.first?.notice.title == "Claude Code ended in atlas-web")
        #expect(said.first?.notice.body == "Investigate dashboard layout shift · after 5 min")
        // After the end has stood for the settle time, not at the instant it is seen.
        #expect(said.first.map { $0.at >= 310 + settle && $0.at <= 310 + settle + 2 } == true)
    }

    @Test func aTurnShorterThanTheThresholdSaysNothing() {
        #expect(run([(0, ready(from: -100)), (10, working(from: 10)), (100, ready(from: 100))], until: 300).isEmpty)
        var short = settings
        short.minimumTurn = 60
        #expect(run([(0, ready(from: -100)), (10, working(from: 10)), (100, ready(from: 100))], until: 300, settings: short).count == 1)
    }

    /// A permission prompt in the middle does not start a new turn: the length is from the first start to the end.
    @Test func aWaitInTheMiddleIsPartOfTheSameTurn() {
        let said = run([(0, ready(from: -100)), (10, working(from: 10)), (100, waiting(from: 100)), (104, working(from: 104)), (250, ready(from: 250))],
                       until: 400)
        #expect(said.map(\.notice.kind) == [.finished])
        #expect(said.first?.notice.body.hasSuffix("after 4 min") == true)
    }

    /// The person pressed Escape. They know.
    @Test func aTurnThePersonStoppedSaysNothing() {
        #expect(run([(0, ready(from: -100)), (10, working(from: 10)), (400, ready(from: 400, interrupted: true))], until: 600).isEmpty)
    }

    /// Codex's own figure is the turn's length, and the span between its two stamps is not a substitute: on this Mac
    /// the two differ in 31 turns, the span always the longer, by as much as 35,164 s. Here the stamps are sixteen
    /// minutes apart and Codex counted ten.
    @Test func codexsRecordedLengthIsUsedNotTheSpanBetweenItsStamps() {
        let start = LiveTurn(phase: .working, since: at(-900), turnID: "t1")
        let end = LiveTurn(finished: true, phase: .ready, since: at(60), ranFor: 600, turnID: "t1")
        let said = run([(0, start), (60, end)], agent: .codex, until: 200, primedBy: nil)
        #expect(said.map(\.notice.body) == ["Investigate dashboard layout shift · turn ran 10 min"])
        #expect(said.first?.notice.title == "Codex finished in atlas-web")
    }

    /// "Worked" is a claim about what the agent was doing; the watch knows only when the turn began and ended, and a
    /// turn that sat thirty minutes at a prompt did not work for thirty-two. So the span is "after", never "worked".
    @Test func aSpanThisWatchSawIsNeverCalledWork() {
        let said = run([(0, ready(from: -100)), (10, working(from: 10)), (130, waiting(from: 130)), (1_930, working(from: 1_930)), (1_990, ready(from: 1_990))],
                       until: 2_100)
        #expect(said.map(\.notice.kind) == [.waiting, .finished])
        #expect(said.last?.notice.body == "Investigate dashboard layout shift · after 33 min")
        for notice in said.map(\.notice) { #expect(!notice.body.contains("worked") && !notice.title.contains("worked")) }
    }

    /// A turn the agent recorded an error for did not finish, and the notice does not say it did.
    @Test func aTurnThatEndedOnAnErrorIsNotCalledFinished() {
        let start = LiveTurn(phase: .working, since: at(0), turnID: "t1")
        let end = LiveTurn(phase: .ready, since: at(840), ranFor: 840, problem: "usage_limit_exceeded", turnID: "t1")
        let said = run([(-2, ready(from: -50, id: "0")), (0, start), (840, end)], agent: .codex, until: 900)
        #expect(said.map(\.notice.title) == ["Codex stopped in atlas-web"])
        #expect(said.first?.notice.body == "Investigate dashboard layout shift · turn ended: usage limit reached · turn ran 14 min")
        // Claude's, from the transcript's last record.
        let claude = run([(0, ready(from: -100)), (10, working(from: 10)), (310, LiveTurn(phase: .ready, since: at(310), problem: "server_error"))], until: 400)
        #expect(claude.map(\.notice.title) == ["Claude Code stopped in atlas-web"])
        #expect(claude.first?.notice.body == "Investigate dashboard layout shift · turn ended: server error · after 5 min")
    }

    /// A Claude turn that was already running when Herdway started: the stamp is when the state was last entered,
    /// so the length is a lower bound, and the notice says so.
    @Test func aTurnMetHalfwayIsAtLeastThatLong() {
        let said = run([(0, working(from: -600)), (60, ready(from: 60))], until: 200, primedBy: nil)
        #expect(said.map(\.notice.body) == ["Investigate dashboard layout shift · after at least 11 min"])
    }

    /// The next turn of a Codex goal starts within a second of the last one finishing. That is not the agent
    /// handing back, and the goal's length — not its last turn's — is what ran.
    @Test func aTurnThatContinuesAtOnceIsOneStretchOfWork() {
        let a = LiveTurn(phase: .working, since: at(0), turnID: "A")
        let aDone = LiveTurn(phase: .ready, since: at(120), ranFor: 120, turnID: "A")
        let b = LiveTurn(phase: .working, since: at(122), turnID: "B")
        let bDone = LiveTurn(phase: .ready, since: at(260), ranFor: 138, turnID: "B")
        let said = run([(-2, ready(from: -50, id: "0")), (0, a), (120, aDone), (122, b), (260, bDone)], agent: .codex, until: 400)
        #expect(said.count == 1)
        #expect(said.first?.at ?? 0 >= 260 + settle)
        // The goal's length, not its last turn's: each turn's own figure is shorter than the stretch.
        #expect(said.first?.notice.body.hasSuffix("after 4 min") == true)
    }

    /// The same goal sampled every half minute, its last turn begun and ended between two samples: still one stretch,
    /// measured from its start. Judged by the last turn's own twenty seconds, the ten-minute goal went unannounced at
    /// the sampling Settings allows, though not at the default.
    @Test func aGoalWhoseLastTurnCameAndWentBetweenSamplesIsStillOneStretch() {
        let a = LiveTurn(phase: .working, since: at(0), turnID: "A")
        let aDone = LiveTurn(phase: .ready, since: at(600), ranFor: 600, turnID: "A")
        let b = LiveTurn(phase: .working, since: at(601), turnID: "B")
        let bDone = LiveTurn(phase: .ready, since: at(621), ranFor: 20, turnID: "B")
        let everyTwo = run([(-2, ready(from: -50, id: "0")), (0, a), (600, aDone), (601, b), (621, bDone)], agent: .codex, until: 900)
        #expect(everyTwo.map(\.notice.kind) == [.finished])
        // Seen ready and not yet settled, then the next turn already ended.
        let unsettled = run([(-2, ready(from: -50, id: "0")), (0, a), (600, aDone), (601, b), (621, bDone)], agent: .codex, until: 900, step: 30)
        #expect(unsettled.map(\.notice.body) == everyTwo.map(\.notice.body))
        // Seen working, then the next turn already ended.
        let late: [(at: TimeInterval, turn: LiveTurn?)] = [(-2, ready(from: -50, id: "0")), (0, a), (605, aDone), (606, b),
                                                           (626, LiveTurn(phase: .ready, since: at(626), ranFor: 20, turnID: "B"))]
        let working = run(late, agent: .codex, until: 900, step: 30)
        #expect(working.map(\.notice.kind) == [.finished])
        #expect(working.first?.notice.body.hasSuffix("after 10 min") == true, "\(working.map(\.notice.body))")
    }

    /// Two turns with a real pause between them are two turns, each judged on its own length.
    @Test func turnsWithAPauseBetweenThemAreSeparate() {
        let said = run([(0, ready(from: -100)), (10, working(from: 10)), (130, ready(from: 130)), (160, working(from: 160)), (280, ready(from: 280))], until: 400)
        #expect(said.isEmpty)   // two minutes each, under the three-minute threshold
    }

    /// A whole short Codex turn between two samples: never seen working, judged by its own figure.
    @Test func aTurnThatCameAndWentBetweenSamplesIsJudgedByItsOwnLength() {
        let before = ready(from: -300, ranFor: 30, id: "t1")
        let after = ready(from: 240, ranFor: 200, id: "t2")
        #expect(run([(0, before), (240, after)], agent: .codex, until: 300).map(\.notice.kind) == [.finished])
        let brief = ready(from: 240, ranFor: 20, id: "t2")
        #expect(run([(0, before), (240, brief)], agent: .codex, until: 300).isEmpty)
    }

    // MARK: Someone who is already there

    /// A notice is for someone who is elsewhere. While the app the session runs in is in front, a wait is given
    /// ninety seconds — time to read a long diff — and is still announced after that, for the person in another
    /// tab of the same terminal.
    @Test func aWaitInFrontOfItsPersonIsGivenLonger() {
        var session = live(turn: waiting(from: 0))
        session.hostApp = LiveHostApp(pid: 600, name: "Ghostty", bundlePath: nil, bundleID: "com.mitchellh.ghostty")
        func said(frontmost: Int32?, upTo end: TimeInterval) -> [TimeInterval] {
            var watch = LiveWatch(entries: [:], primed: true)
            var working = session
            working.turn = LiveTurn(phase: .working, since: at(-30))
            watch = LiveNotifier.decide([working], watch: watch, settings: settings, frontmost: frontmost, now: at(-30)).watch
            var out: [TimeInterval] = []
            for t in stride(from: 0.0, through: end, by: 2) {
                let decision = LiveNotifier.decide([session], watch: watch, settings: settings, frontmost: frontmost, now: at(t))
                watch = decision.watch
                if !decision.deliver.isEmpty { out.append(t) }
            }
            return out
        }
        #expect(said(frontmost: 999, upTo: 200) == [LiveNotifier.waitGrace])            // another app in front
        #expect(said(frontmost: nil, upTo: 200) == [LiveNotifier.waitGrace])            // nothing known to be in front
        #expect(said(frontmost: 600, upTo: 60).isEmpty)                                  // its own app in front
        #expect(said(frontmost: 600, upTo: 200) == [LiveNotifier.waitGraceInFront])
        #expect(LiveNotifier.waitGraceInFront > LiveNotifier.waitGrace)
    }

    /// Leaving the app after the short grace has passed is the moment the person stopped being there.
    @Test func leavingTheAppAnnouncesAWaitThatHasStoodLongEnough() {
        var session = live(turn: waiting(from: 0))
        session.hostApp = LiveHostApp(pid: 600, name: "Ghostty", bundlePath: nil, bundleID: "com.mitchellh.ghostty")
        var working = session
        working.turn = LiveTurn(phase: .working, since: at(-30))
        var watch = LiveNotifier.decide([working], watch: LiveWatch(entries: [:], primed: true), settings: settings, frontmost: 600, now: at(-30)).watch
        for t in stride(from: 0.0, through: 40, by: 2) {
            let decision = LiveNotifier.decide([session], watch: watch, settings: settings, frontmost: 600, now: at(t))
            #expect(decision.deliver.isEmpty)
            watch = decision.watch
        }
        #expect(LiveNotifier.decide([session], watch: watch, settings: settings, frontmost: 999, now: at(42)).deliver.map(\.kind) == [.waiting])
    }

    /// A turn that finished in front of its person is not announced — not then, and not later for their having
    /// looked away. A session with no app above it is never "in front".
    @Test func aTurnThatEndsInFrontOfItsPersonIsNotAnnounced() {
        func said(hostPID: Int32?, frontmost: Int32?, leavingAt: TimeInterval? = nil, bundleID: String? = "com.apple.Terminal") -> [LiveNotice.Kind] {
            var watch = LiveWatch(entries: [:], primed: true)
            var out: [LiveNotice.Kind] = []
            for t in stride(from: 0.0, through: 400, by: 2) {
                var session = live(turn: t < 10 ? ready(from: -100) : t < 310 ? working(from: 10) : ready(from: 310))
                session.hostApp = hostPID.map { LiveHostApp(pid: $0, name: "Terminal", bundlePath: nil, bundleID: bundleID) }
                let front = leavingAt.map { t >= $0 ? 999 : frontmost } ?? frontmost
                let decision = LiveNotifier.decide([session], watch: watch, settings: settings, frontmost: front, now: at(t))
                watch = decision.watch
                out += decision.deliver.map(\.kind)
            }
            return out
        }
        #expect(said(hostPID: 600, frontmost: 999) == [.finished])
        #expect(said(hostPID: 600, frontmost: 600).isEmpty)
        #expect(said(hostPID: 600, frontmost: 600, leavingAt: 330).isEmpty)
        #expect(said(hostPID: nil, frontmost: 600) == [.finished])
        #expect(said(hostPID: 600, frontmost: nil) == [.finished])
        // An editor in front says nothing about where its person is looking: the agent runs in a panel that may
        // be hidden, and the editor is in front all day. Its notices are not held back — nor an unknown app's.
        #expect(said(hostPID: 600, frontmost: 600, bundleID: "com.microsoft.VSCode") == [.finished])
        #expect(said(hostPID: 600, frontmost: 600, bundleID: nil) == [.finished])
    }

    @Test func aWaitInAnEditorIsAnnouncedAtTheOrdinaryGrace() {
        var session = live(turn: waiting(from: 0))
        session.hostApp = LiveHostApp(pid: 600, name: "Code", bundlePath: nil, bundleID: "com.microsoft.VSCode")
        var working = session
        working.turn = LiveTurn(phase: .working, since: at(-30))
        var watch = LiveNotifier.decide([working], watch: LiveWatch(entries: [:], primed: true), settings: settings, frontmost: 600, now: at(-30)).watch
        var said: [TimeInterval] = []
        for t in stride(from: 0.0, through: 120, by: 2) {
            let decision = LiveNotifier.decide([session], watch: watch, settings: settings, frontmost: 600, now: at(t))
            watch = decision.watch
            if !decision.deliver.isEmpty { said.append(t) }
        }
        #expect(said == [LiveNotifier.waitGrace])
    }

    // MARK: Baseline and bookkeeping

    /// What was already true when Herdway started watching is a baseline, not news.
    @Test func whatWasAlreadyTrueAtLaunchIsNotNews() {
        #expect(run([(0, waiting(from: -3_600))], until: 120, primedBy: nil).isEmpty)
        #expect(run([(0, ready(from: -30, ranFor: 900))], until: 120, primedBy: nil).isEmpty)
    }

    /// A session that appears later is new work: its wait is news, and a turn it runs is announced when it ends.
    @Test func aSessionThatAppearsLaterIsWatchedFromItsFirstSample() {
        #expect(run([(10, waiting(from: 8))], until: 100).map(\.notice.kind) == [.waiting])
        #expect(run([(10, ready(from: 9)), (20, working(from: 20)), (220, ready(from: 220))], until: 300).map(\.notice.kind) == [.finished])
        // Ready when first seen: it has finished nothing this watch saw.
        #expect(run([(10, ready(from: -500, ranFor: 900))], until: 100).isEmpty)
    }

    /// A session that ends is forgotten — once it has been gone for more samples than a torn read can explain,
    /// however far apart the samples are.
    @Test func aSessionThatEndsIsForgottenAfterAFewSamples() {
        var watch = LiveNotifier.decide([live(turn: working(from: 0))], watch: LiveWatch(), settings: settings, now: noon).watch
        #expect(watch.entries.count == 1)
        for missed in 1...LiveNotifier.absenceLimit {
            watch = LiveNotifier.decide([], watch: watch, settings: settings, now: at(Double(missed) * 30)).watch
            #expect(watch.entries.count == 1 && watch.primed, "forgotten after \(missed)")
        }
        watch = LiveNotifier.decide([], watch: watch, settings: settings, now: at(200)).watch
        #expect(watch.entries.isEmpty && watch.primed)
        // Seen again in between, the count starts over.
        var again = LiveNotifier.decide([live(turn: working(from: 0))], watch: LiveWatch(), settings: settings, now: noon).watch
        for t in stride(from: 2.0, through: 40, by: 2) {
            again = LiveNotifier.decide(Int(t / 2).isMultiple(of: 3) ? [live(turn: working(from: 0))] : [], watch: again, settings: settings, now: at(t)).watch
            #expect(again.entries.count == 1)
        }
    }

    /// The interval between samples is the person's to set, up to thirty seconds. What is remembered must not
    /// depend on it: a session sampled every half minute is the same session each time.
    @Test func whatIsRememberedDoesNotDependOnTheSampleInterval() {
        let said = run([(0, ready(from: -100)), (30, working(from: 12)), (330, ready(from: 310))], until: 600, step: 30)
        #expect(said.map(\.notice.kind) == [.finished])
        #expect(said.first?.notice.body == "Investigate dashboard layout shift · after 4 min")
        #expect(run([(0, working(from: 0)), (30, waiting(from: 10))], until: 600, step: 30).map(\.notice.kind) == [.waiting])
    }

    /// Claude Code rewrites its session file in place at the moment its state changes, and a sample that reads half
    /// of one skips the session. Coming back from that it is the same session: a wait already announced is not
    /// announced again, and a wait that was the baseline at launch does not become news.
    @Test func aSampleThatMissesASessionDoesNotMakeItNew() {
        let session = live(turn: waiting(from: 0))
        var watch = LiveWatch(entries: [:], primed: true)
        watch = LiveNotifier.decide([live(turn: working(from: -30))], watch: watch, settings: settings, now: at(-30)).watch
        var said = 0
        for t in stride(from: 0.0, through: 120, by: 2) {
            let missing = t == 40 || t == 42   // two samples in a row that could not read the file
            let decision = LiveNotifier.decide(missing ? [] : [session], watch: watch, settings: settings, now: at(t))
            watch = decision.watch
            said += decision.deliver.count
            #expect(decision.withdraw.isEmpty, "withdrawn at \(t)")
        }
        #expect(said == 1)
        // The baseline at launch, with a missed sample right after it.
        var baseline = LiveNotifier.decide([session], watch: LiveWatch(), settings: settings, now: at(0)).watch
        var afterBaseline = 0
        for t in stride(from: 2.0, through: 120, by: 2) {
            let decision = LiveNotifier.decide(t == 2 ? [] : [session], watch: baseline, settings: settings, now: at(t))
            baseline = decision.watch
            afterBaseline += decision.deliver.count
        }
        #expect(afterBaseline == 0)
    }

    /// One session id held by two processes. Under one key each overwrote the other on every sample and announced
    /// on every sample: 21 notices in 40 seconds. Claude's key carries the pid, so each is its own; and two rows
    /// that do share a key speak once.
    @Test func twoProcessesOnOneSessionDoNotAnnounceOnEverySample() {
        let waitingOne = live(id: "shared", pid: 100, turn: waiting(from: 0))
        let workingOne = live(id: "shared", pid: 200, turn: working(from: -50))
        #expect(waitingOne.watchKey != workingOne.watchKey)
        var watch = LiveWatch(entries: [:], primed: true)
        watch = LiveNotifier.decide([live(id: "shared", pid: 100, turn: working(from: -60)), workingOne], watch: watch, settings: settings, now: at(-10)).watch
        var said: [LiveNotice] = []
        for t in stride(from: 0.0, through: 60, by: 2) {
            let decision = LiveNotifier.decide([waitingOne, workingOne], watch: watch, settings: settings, now: at(t))
            watch = decision.watch
            said += decision.deliver
        }
        #expect(said.map(\.kind) == [.waiting])
        #expect(said.first?.sessionID == "claude|shared|100")
        // Two rows that do share a key — the reviewer's case, as it was before the pid joined the key: a waiting row
        // and a working row overwriting each other's memory announced the wait on every sample, 21 times in 40
        // seconds. The first row under a key speaks, once.
        let sameWaiting = live(id: "shared", pid: 100, turn: waiting(from: 0))
        let sameWorking = live(id: "shared", pid: 100, turn: working(from: -50))
        #expect(sameWaiting.watchKey == sameWorking.watchKey)
        var shared = LiveWatch(entries: [:], primed: true)
        shared = LiveNotifier.decide([sameWorking, sameWorking], watch: shared, settings: settings, now: at(-10)).watch
        var storm: [LiveNotice] = []
        for t in stride(from: 0.0, through: 60, by: 2) {
            let decision = LiveNotifier.decide([sameWaiting, sameWorking], watch: shared, settings: settings, now: at(t))
            shared = decision.watch
            storm += decision.deliver
        }
        #expect(storm.count == 1 && shared.entries.count == 1)
    }

    /// A sub-agent thread takes a writer lock of its own and so is listed; its turns are its parent's business.
    @Test func aSpawnedThreadIsNeverAnnounced() {
        var watch = LiveWatch(entries: [:], primed: true)
        var said = 0
        for t in stride(from: 0.0, through: 400, by: 2) {
            var session = live(.codex, turn: t < 300 ? LiveTurn(phase: .working, since: at(0), turnID: "t1")
                                                      : LiveTurn(phase: .ready, since: at(300), ranFor: 300, turnID: "t1"))
            session.spawned = true
            let decision = LiveNotifier.decide([session], watch: watch, settings: settings, now: at(t))
            watch = decision.watch
            said += decision.deliver.count
        }
        #expect(said == 0)
    }

    /// "Is waiting for you", left in Notification Center after the answer, is a sentence that stopped being true.
    @Test func anAnsweredWaitTakesItsNoticeBack() {
        var watch = LiveWatch(entries: [:], primed: true)
        watch = LiveNotifier.decide([live(turn: working(from: -30))], watch: watch, settings: settings, now: at(-30)).watch
        var posted: [String] = []
        for t in stride(from: 0.0, through: 40, by: 2) {
            let decision = LiveNotifier.decide([live(turn: waiting(from: 0))], watch: watch, settings: settings, now: at(t))
            watch = decision.watch
            posted += decision.deliver.map(\.id)
            #expect(decision.withdraw.isEmpty)
        }
        #expect(posted.count == 1)
        let answered = LiveNotifier.decide([live(turn: working(from: 42))], watch: watch, settings: settings, now: at(42))
        #expect(answered.withdraw == posted)
        // And once only.
        #expect(LiveNotifier.decide([live(turn: working(from: 42))], watch: answered.watch, settings: settings, now: at(44)).withdraw.isEmpty)
        // A session that goes for good takes its notice with it too.
        var gone = watch
        for missed in 1...LiveNotifier.absenceLimit {
            let decision = LiveNotifier.decide([], watch: gone, settings: settings, now: at(42 + Double(missed) * 2))
            #expect(decision.withdraw.isEmpty)
            gone = decision.watch
        }
        #expect(LiveNotifier.decide([], watch: gone, settings: settings, now: at(60)).withdraw == posted)
        // With the switch off nothing was posted, so there is nothing to take back.
        var off = settings
        off.waiting = false
        var quiet = LiveWatch(entries: [:], primed: true)
        quiet = LiveNotifier.decide([live(turn: working(from: -30))], watch: quiet, settings: off, now: at(-30)).watch
        quiet = LiveNotifier.decide([live(turn: waiting(from: 0))], watch: quiet, settings: off, now: at(0)).watch
        quiet = LiveNotifier.decide([live(turn: waiting(from: 0))], watch: quiet, settings: off, now: at(40)).watch
        #expect(LiveNotifier.decide([live(turn: working(from: 42))], watch: quiet, settings: off, now: at(42)).withdraw.isEmpty)
    }

    /// A session with no turn state is not watched at all: nothing is ever said about it.
    @Test func anAgentThatRecordsNoStateIsNeverAnnounced() {
        #expect(run([(0, nil)], agent: .antigravity, until: 600).isEmpty)
        #expect(LiveNotifier.decide([live(.antigravity, turn: nil)], watch: LiveWatch(), settings: settings, now: noon).watch.entries.isEmpty)
    }

    /// A Codex thread's holder pid is looked up on every sample and can come back unknown for one of them. What
    /// is remembered about its turn must survive that.
    @Test func whatIsRememberedDoesNotDependOnThePid() {
        var watch = LiveWatch(entries: [:], primed: true)
        let start = LiveTurn(phase: .working, since: at(0), turnID: "t1")
        watch = LiveNotifier.decide([live(.codex, pid: 77, turn: start)], watch: watch, settings: settings, now: at(0)).watch
        watch = LiveNotifier.decide([live(.codex, pid: nil, turn: start)], watch: watch, settings: settings, now: at(2)).watch
        let end = LiveTurn(phase: .ready, since: at(300), turnID: "t1")
        watch = LiveNotifier.decide([live(.codex, pid: 77, turn: end)], watch: watch, settings: settings, now: at(300)).watch
        let said = LiveNotifier.decide([live(.codex, pid: 77, turn: end)], watch: watch, settings: settings, now: at(306)).deliver
        #expect(said.map(\.kind) == [.finished])
    }

    @Test func aNoticeNamesItsSession() {
        let session = live(.codex, id: "019a|odd", turn: waiting(from: 0))
        let notice = LiveNotifier.waitingNotice(session, since: at(0))
        #expect(notice.id.hasPrefix(LiveNotice.idPrefix))
        #expect(LiveNotifier.sessionID(ofNotice: notice.id) == session.watchKey)
        #expect(notice.sessionID == "codex|019a|odd")
        // Claude's carries the pid, and still comes back whole.
        let claude = LiveNotifier.waitingNotice(live(id: "abc", pid: 77, turn: waiting(from: 0)), since: at(0))
        #expect(LiveNotifier.sessionID(ofNotice: claude.id) == "claude|abc|77")
        #expect(LiveNotifier.sessionID(ofNotice: "low|claude|five_hour|1791128400") == nil)
        #expect(LiveNotifier.sessionID(ofNotice: "live|x") == nil)
        let finished = LiveNotifier.endedNotice(session, ranFor: 600, watched: false, atLeast: false, key: "t1")
        #expect(LiveNotifier.sessionID(ofNotice: finished.id) == session.watchKey)
    }

    @Test func aSessionWithNoFolderIsNamedByItself() {
        let bare = live(name: "Untitled thread", cwd: "", turn: waiting(from: 0))
        #expect(LiveNotifier.waitingNotice(bare, since: at(0)).body == "Untitled thread · permission prompt")
        #expect(LiveNotifier.endedNotice(bare, ranFor: 600, watched: true, atLeast: false, key: "k").title == "Claude Code ended a turn")
        // And one named after its folder is not named twice.
        let same = live(name: "atlas-web", turn: waiting(from: 0, for: nil))
        #expect(LiveNotifier.waitingNotice(same, since: at(0)).body == "atlas-web")
    }

    /// A card states a duration; "at least" belongs in a sentence. So a watched length that is only a lower bound
    /// is not offered to the card.
    @Test func theCardGetsOnlyALengthThisWatchSawWhole() {
        var watch = LiveWatch(entries: [:], primed: true)
        watch = LiveNotifier.decide([live(turn: ready(from: -10))], watch: watch, settings: settings, now: at(0)).watch
        watch = LiveNotifier.decide([live(turn: working(from: 10))], watch: watch, settings: settings, now: at(10)).watch
        watch = LiveNotifier.decide([live(turn: ready(from: 130))], watch: watch, settings: settings, now: at(130)).watch
        #expect(watch.watchedTurnLength(of: "claude|s1|4242") == 120)
        var bounded = LiveNotifier.decide([live(turn: working(from: -600))], watch: LiveWatch(), settings: settings, now: at(0)).watch
        bounded = LiveNotifier.decide([live(turn: ready(from: 60))], watch: bounded, settings: settings, now: at(60)).watch
        #expect(bounded.watchedTurnLength(of: "claude|s1|4242") == nil)
        #expect(watch.watchedTurnLength(of: "claude|other") == nil)
    }

    @Test func theSettingsOfferTheDefault() {
        #expect(LiveNotifier.turnChoices.contains(LiveNotifier.defaultTurnMinutes))
        #expect(SettingsCopy.turnChoices(including: 3) == [1, 3, 5, 10])
        // A stored value outside the list is kept as its own row rather than replaced by the nearest one.
        #expect(SettingsCopy.turnChoices(including: 7) == [1, 3, 5, 7, 10])
        #expect(Preferences.Stored().liveFinishedMinutes == 3)
        #expect(Preferences.Stored().notifyLiveWaiting && Preferences.Stored().notifyLiveFinished)
    }

    /// A preference file hand-edited to a turn length no turn has: held to a range, as every stored number is.
    @Test func aStoredThresholdIsHeldToARange() throws {
        func decoded(_ json: String) throws -> Preferences.Stored { try JSONDecoder().decode(Preferences.Stored.self, from: Data(json.utf8)) }
        #expect(try decoded(#"{"liveFinishedMinutes": 0}"#).liveFinishedMinutes == 1)
        #expect(try decoded(#"{"liveFinishedMinutes": 100000}"#).liveFinishedMinutes == 240)
        #expect(try decoded(#"{"notifyLiveWaiting": false}"#).notifyLiveWaiting == false)
        // A file from before these keys existed keeps every default.
        #expect(try decoded("{}") == Preferences.Stored())
    }
}

// MARK: - The app above a session

@Suite struct SessionHostTests {
    private func app(_ pid: Int32, _ name: String) -> LiveHostApp { LiveHostApp(pid: pid, name: name, bundlePath: "/Applications/\(name).app") }

    /// claude → zsh → login → Ghostty.
    @Test func aTerminalIsFoundAboveTheShell() {
        let parents: [Int32: Int32] = [900: 800, 800: 700, 700: 600, 600: 1]
        let host = SessionHost.host(of: 900, parent: { parents[$0] }, app: { $0 == 600 ? self.app(600, "Ghostty") : nil })
        #expect(host == app(600, "Ghostty"))
    }

    /// An editor's helpers are not regular apps; the app above them is. `app` answers only for the regular one,
    /// as `SessionHost.regularApp` does.
    @Test func anEditorIsFoundAboveItsHelpers() {
        let parents: [Int32: Int32] = [900: 800, 800: 750, 750: 740, 740: 500, 500: 1]
        #expect(SessionHost.host(of: 900, parent: { parents[$0] }, app: { $0 == 500 ? self.app(500, "Code") : nil })?.name == "Code")
    }

    /// Under tmux or sshd there is no app above the session on this Mac, and none is named.
    @Test func aSessionWithNoAppAboveItHasNoHost() {
        let parents: [Int32: Int32] = [900: 800, 800: 700, 700: 1]
        #expect(SessionHost.host(of: 900, parent: { parents[$0] }, app: { _ in nil }) == nil)
        // launchd itself is never asked.
        var asked: [Int32] = []
        _ = SessionHost.host(of: 900, parent: { parents[$0] }, app: { asked.append($0); return nil })
        #expect(asked == [900, 800, 700])
    }

    @Test func aProcessThatHasGoneOrATreeThatLoopsEndsTheWalk() {
        #expect(SessionHost.host(of: 900, parent: { _ in nil }, app: { _ in nil }) == nil)
        let loop: [Int32: Int32] = [900: 800, 800: 900]
        #expect(SessionHost.host(of: 900, parent: { loop[$0] }, app: { _ in nil }) == nil)
        #expect(SessionHost.host(of: 0, parent: { _ in 5 }, app: { _ in self.app(5, "X") }) == nil)
        // A chain longer than any real one stops rather than walking forever.
        #expect(SessionHost.host(of: 1_000, parent: { $0 + 1 }, app: { _ in nil }) == nil)
    }

    /// The process itself can be the app: Codex Desktop's thread holder sits under ChatGPT, but a session whose
    /// own pid is a regular app is its own host.
    @Test func theProcessItselfIsAskedFirst() {
        #expect(SessionHost.host(of: 900, parent: { _ in 1 }, app: { $0 == 900 ? self.app(900, "ChatGPT") : nil })?.name == "ChatGPT")
    }

    @Test func theButtonSaysWhichAppAndWhatItDoesNotDo() {
        let ghostty = app(600, "Ghostty")
        #expect(LiveStateCopy.jumpTitle(ghostty) == "Open Ghostty")
        #expect(LiveStateCopy.jumpHelp(ghostty).contains("does not pick the tab"))
    }

    /// This test process has a parent, and no pid is launchd's child of itself: the kernel call answers.
    @Test func theKernelKnowsAProcesssParent() {
        let me = ProcessInfo.processInfo.processIdentifier
        #expect(SessionHost.parentPID(of: me) == getppid())
        #expect(SessionHost.parentPID(of: -1) == nil)
    }
}

// MARK: - The model

@MainActor
@Suite(.sandboxedWrites) struct LiveModelTests {
    /// Posts nothing; records what it was asked to post.
    final class Recorder: NoticeDelivery, @unchecked Sendable {
        var status: NoticeAuthorization = .allowed
        var live: [LiveNotice] = []
        var requests = 0
        func authorization() async -> NoticeAuthorization { status }
        func requestAuthorization() async -> Bool { requests += 1; return status == .allowed }
        func post(_ notice: QuotaNotice) async -> Bool { true }
        func post(_ notice: LiveNotice) async -> Bool { live.append(notice); return true }
        var withdrawn: [String] = []
        func withdraw(_ ids: [String]) async { withdrawn += ids }
        func cancel(_ ids: [String]) async {}
    }

    private func model(firstLaunchDone: Bool = true, edit: (inout Preferences.Stored) -> Void = { _ in }) -> (AppModel, Recorder) {
        let defaults = MemoryDefaults(suiteName: TestSandbox.defaultsDomain("live"))!
        var stored = Preferences.Stored()
        stored.firstLaunchDone = firstLaunchDone
        edit(&stored)
        defaults.set((try? JSONEncoder().encode(stored)) ?? Data(), forKey: "herdway.preferences.v1")
        let model = AppModel(preferences: Preferences(defaults: defaults))
        let recorder = Recorder()
        model.noticeDelivery = recorder
        model.hostResolver = { pid in pid == 4242 ? LiveHostApp(pid: 600, name: "Ghostty", bundlePath: nil) : nil }
        // Some other app is in front, whatever is in front of the Mac running the suite.
        model.frontmostApp = { 999 }
        return (model, recorder)
    }
    private func snapshot(_ sessions: [LiveSession], at now: Date) -> RuntimeSnapshot {
        var snap = RuntimeSnapshot()
        snap.liveSessions = sessions
        snap.sampledAt = now
        return snap
    }
    /// Lets the detached delivery task run.
    private func settle() async { for _ in 0..<20 { await Task.yield() }; try? await Task.sleep(for: .milliseconds(30)) }

    @Test func aSampleSaysWhoIsWaitingAndFindsTheirApp() async {
        let (model, _) = model()
        model.applyRuntime(snapshot([live(id: "a", turn: turn(.working, ago: 60)),
                                     live(id: "b", cwd: "/Users/ana/code/orbit-cli", pid: 9, turn: turn(.waiting, ago: 5, waitingFor: "permission prompt"))], at: noon), now: noon)
        #expect(model.liveSessionCount == 2)
        #expect(model.waitingForYou == ["orbit-cli"])
        #expect(model.runtime.liveSessions.first { $0.sessionId == "a" }?.hostApp?.name == "Ghostty")
        #expect(model.runtime.liveSessions.first { $0.sessionId == "b" }?.hostApp == nil)
        model.applyRuntime(snapshot([live(id: "a", turn: turn(.working, ago: 62))], at: noon.addingTimeInterval(2)), now: noon.addingTimeInterval(2))
        #expect(model.waitingForYou.isEmpty)
    }

    @Test func aWaitIsPostedOnceThroughTheDelivery() async {
        let (model, recorder) = model()
        model.applyRuntime(snapshot([], at: noon), now: noon)   // the baseline
        var t: TimeInterval = 2
        model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .working, since: noon))], at: noon), now: noon.addingTimeInterval(t))
        while t <= 60 {
            t += 2
            model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .waiting, since: noon.addingTimeInterval(4), waitingFor: "permission prompt"))],
                                        at: noon.addingTimeInterval(t)), now: noon.addingTimeInterval(t))
        }
        await settle()
        #expect(recorder.live.map(\.kind) == [.waiting])
        #expect(recorder.live.first?.sessionID == "claude|s1|4242")
    }

    @Test func nothingIsPostedBeforeTheWelcomeIsAnsweredOrWithTheSwitchOff() async {
        for (label, pair) in [("welcome", model(firstLaunchDone: false)), ("switch", model { $0.notifyLiveWaiting = false })] {
            let (model, recorder) = pair
            model.applyRuntime(snapshot([], at: noon), now: noon)
            model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .working, since: noon))], at: noon), now: noon.addingTimeInterval(2))
            for t in stride(from: 4.0, through: 60, by: 2) {
                model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .waiting, since: noon.addingTimeInterval(4), waitingFor: "permission prompt"))],
                                            at: noon.addingTimeInterval(t)), now: noon.addingTimeInterval(t))
            }
            await settle()
            #expect(recorder.live.isEmpty, "\(label): posted \(recorder.live)")
            #expect(recorder.requests == 0, "\(label): asked macOS")
            // The state is still shown; only the notice is withheld.
            #expect(model.waitingForYou == ["atlas-web"], "\(label)")
        }
    }

    /// A dialog that opens over running work is Claude Code's own, pausing the turn. The model writes what the
    /// watch saw onto the session, so the dot, the badge and the sidebar pulse count it — and a dialog on an idle session,
    /// under the same word, counts for nothing.
    @Test func aDialogOverRunningWorkIsCountedAsWaiting() async {
        let (model, _) = model()
        let dialog = LiveTurn(phase: .waiting, since: noon.addingTimeInterval(4), waitingFor: "dialog open")
        model.applyRuntime(snapshot([live(id: "busy", turn: LiveTurn(phase: .working, since: noon)),
                                     live(id: "idle", cwd: "/Users/ana/code/ledger-api", pid: 5, turn: LiveTurn(phase: .ready, since: noon))], at: noon), now: noon)
        model.applyRuntime(snapshot([live(id: "busy", turn: dialog), live(id: "idle", cwd: "/Users/ana/code/ledger-api", pid: 5, turn: dialog)],
                                    at: noon), now: noon.addingTimeInterval(4))
        #expect(model.waitingForYou == ["atlas-web"])
        #expect(model.runtime.liveSessions.first { $0.sessionId == "busy" }?.waitStoppedWork == true)
        #expect(model.runtime.liveSessions.first { $0.sessionId == "idle" }?.waitStoppedWork == false)
        #expect(model.runtime.liveSessions.first { $0.sessionId == "busy" }?.callsForYou == true)
        // Not a wait at all: nothing to say about what it stopped.
        model.applyRuntime(snapshot([live(id: "busy", turn: LiveTurn(phase: .working, since: noon.addingTimeInterval(8)))], at: noon), now: noon.addingTimeInterval(8))
        #expect(model.runtime.liveSessions.first?.waitStoppedWork == nil)
        #expect(model.waitingForYou.isEmpty)
    }

    /// The waiting notice is taken back out of Notification Center when the wait is answered.
    @Test func anAnsweredWaitIsWithdrawnThroughTheDelivery() async {
        let (model, recorder) = model()
        model.applyRuntime(snapshot([], at: noon), now: noon)
        model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .working, since: noon))], at: noon), now: noon.addingTimeInterval(2))
        for t in stride(from: 4.0, through: 30, by: 2) {
            model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .waiting, since: noon.addingTimeInterval(4), waitingFor: "permission prompt"))],
                                        at: noon), now: noon.addingTimeInterval(t))
        }
        await settle()
        #expect(recorder.live.count == 1 && recorder.withdrawn.isEmpty)
        model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .working, since: noon.addingTimeInterval(32)))], at: noon), now: noon.addingTimeInterval(32))
        await settle()
        #expect(recorder.withdrawn == recorder.live.map(\.id))
    }

    @Test(arguments: ["answered", "ended", "disabled"])
    func aWaitThatChangesDuringDeliveryDoesNotLeaveAStaleNotice(_ change: String) async throws {
        @MainActor final class SlowPost: NoticeDelivery {
            var release: CheckedContinuation<Void, Never>?
            var attempted: LiveNotice?
            var visible: Set<String> = []
            var withdrawn: [String] = []
            func authorization() async -> NoticeAuthorization { .allowed }
            func requestAuthorization() async -> Bool { true }
            func post(_ notice: QuotaNotice) async -> Bool { true }
            func post(_ notice: LiveNotice) async -> Bool {
                attempted = notice
                await withCheckedContinuation { release = $0 }
                visible.insert(notice.id)
                return true
            }
            func withdraw(_ ids: [String]) async {
                withdrawn += ids
                visible.subtract(ids)
            }
            func cancel(_ ids: [String]) async {}
        }
        let (model, _) = model()
        let delivery = SlowPost()
        model.noticeDelivery = delivery
        model.applyRuntime(snapshot([], at: noon), now: noon)
        model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .working, since: noon))], at: noon),
                           now: noon.addingTimeInterval(2))
        for t in stride(from: 4.0, through: 30, by: 2) {
            model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .waiting, since: noon.addingTimeInterval(4),
                                                            waitingFor: "permission prompt"))], at: noon),
                               now: noon.addingTimeInterval(t))
        }
        await settle()
        let release = try #require(delivery.release)
        defer { delivery.release = nil }
        let id = try #require(delivery.attempted?.id)
        if change == "disabled" {
            model.preferences.notifyLiveWaiting = false
        } else {
            let sessions = change == "ended" ? [] : [live(turn: LiveTurn(phase: .working, since: noon.addingTimeInterval(32)))]
            // Missing sessions survive a few samples so one incomplete process read cannot withdraw
            // their notice. Move past that grace before releasing the outstanding delivery.
            for sample in 0...(change == "ended" ? LiveNotifier.absenceLimit : 0) {
                model.applyRuntime(snapshot(sessions, at: noon), now: noon.addingTimeInterval(32 + Double(sample * 2)))
            }
            await settle()
            #expect(delivery.withdrawn == [id], "the old withdrawal finishes before the pending post")
        }
        release.resume()
        await settle()
        #expect(delivery.visible.isEmpty, "delivery must recheck the wait and preference after macOS accepts the notice")
    }

    /// A wait answered while macOS was still asking whether Herdway may post is not posted afterwards.
    @Test func aWaitAnsweredBeforeItCouldBePostedIsNotPosted() async {
        final class Slow: NoticeDelivery, @unchecked Sendable {
            var live: [LiveNotice] = []
            var release: CheckedContinuation<Void, Never>?
            func authorization() async -> NoticeAuthorization { .allowed }
            func requestAuthorization() async -> Bool { await withCheckedContinuation { release = $0 }; return true }
            func post(_ notice: QuotaNotice) async -> Bool { true }
            func post(_ notice: LiveNotice) async -> Bool { live.append(notice); return true }
            func cancel(_ ids: [String]) async {}
        }
        let (model, _) = model()
        let slow = Slow()
        model.noticeDelivery = slow
        model.applyRuntime(snapshot([], at: noon), now: noon)
        model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .working, since: noon))], at: noon), now: noon.addingTimeInterval(2))
        for t in stride(from: 4.0, through: 30, by: 2) {
            model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .waiting, since: noon.addingTimeInterval(4), waitingFor: "permission prompt"))],
                                        at: noon), now: noon.addingTimeInterval(t))
        }
        await settle()
        #expect(slow.release != nil && slow.live.isEmpty)
        // Answered while the question is still up.
        model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .working, since: noon.addingTimeInterval(32)))], at: noon), now: noon.addingTimeInterval(32))
        slow.release?.resume()
        await settle()
        #expect(slow.live.isEmpty)
    }

    /// Claude's session file records no turn length; the card shows the one Herdway watched.
    @Test func aClaudeCardShowsTheTurnLengthHerdwayWatched() async {
        let (model, _) = model()
        model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .ready, since: noon.addingTimeInterval(-50)))], at: noon), now: noon)
        model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .working, since: noon.addingTimeInterval(2)))], at: noon), now: noon.addingTimeInterval(2))
        model.applyRuntime(snapshot([live(turn: LiveTurn(phase: .ready, since: noon.addingTimeInterval(92)))], at: noon), now: noon.addingTimeInterval(92))
        #expect(model.runtime.liveSessions.first?.turn?.ranFor == 90)
    }

    @Test func aClickGoesToTheSessionsAppOrToLiveRuntime() async {
        let (model, _) = model()
        var activated: [LiveHostApp] = []
        model.hostActivator = { activated.append($0); return true }
        model.applyRuntime(snapshot([live(turn: turn(.waiting, ago: 30, waitingFor: "permission prompt"))], at: noon), now: noon)
        #expect(model.jump(to: model.runtime.liveSessions[0]))
        #expect(activated.map(\.name) == ["Ghostty"])
        // A session with no app above it: nothing to bring forward.
        #expect(!model.jump(to: live(id: "tmux", pid: 9, turn: nil)))
        // And an app that has gone since is not claimed to have been opened.
        model.hostActivator = { _ in false }
        #expect(!model.jump(to: model.runtime.liveSessions[0]))
        // A terminal that restarted and restored its sessions is a new app over the same shell: it is looked for
        // again before the button is allowed to do nothing, and the next sample carries the new one.
        let restored = LiveHostApp(pid: 900, name: "Ghostty", bundlePath: nil)
        model.hostResolver = { _ in restored }
        activated = []
        model.hostActivator = { activated.append($0); return $0.pid == 900 }
        #expect(model.jump(to: model.runtime.liveSessions[0]))
        #expect(activated.map(\.pid) == [600, 900])
        model.applyRuntime(snapshot([live(turn: turn(.waiting, ago: 32, waitingFor: "permission prompt"))], at: noon), now: noon.addingTimeInterval(2))
        #expect(model.runtime.liveSessions[0].hostApp == restored)
    }

    @Test func liveNoticeClickDoesNotActivateHostOrNavigateDuringPrivacyMode() async {
        let (model, _) = model()
        var activated: [LiveHostApp] = []
        model.hostActivator = { activated.append($0); return true }
        let waiting = live(turn: turn(.waiting, ago: 30, waitingFor: "permission prompt"))
        model.applyRuntime(snapshot([waiting], at: noon), now: noon)

        model.privacyMode = true
        model.openFromLiveNotice(waiting.watchKey)
        #expect(activated.isEmpty)
        #expect(model.sectionRequest == nil)

        model.privacyMode = false
        model.openFromLiveNotice(waiting.watchKey)
        #expect(activated.map(\.name) == ["Ghostty"])
    }
}

// MARK: - Renders

@MainActor
@Suite(.sandboxedWrites) struct LiveStateRenderTests {
    private func cards(_ scheme: ColorScheme) -> some View {
        let host = LiveHostApp(pid: 600, name: "Ghostty", bundlePath: nil)
        var waitingSession = live(id: "w", turn: turn(.waiting, ago: 125, waitingFor: "permission prompt"))
        waitingSession.hostApp = host
        waitingSession.contextTokens = 74_300
        waitingSession.contextSeries = [41_000, 52_000, 60_500, 74_300]
        var workingSession = live(.codex, id: "c", name: "Implement device flow for orbit login", cwd: "/Users/ana/code/orbit-cli",
                                  turn: turn(.working, ago: 370))
        workingSession.hostApp = LiveHostApp(pid: 700, name: "ChatGPT", bundlePath: nil)
        workingSession.contextTokens = 23_300
        workingSession.contextWindow = 258_000
        var readySession = live(id: "r", name: "Fix one-cent drift in nightly balance job", cwd: "/Users/ana/code/ledger-api",
                                turn: turn(.ready, ago: 185, ranFor: 845))
        readySession.contextTokens = 40_500
        let running = live(.antigravity, id: "g", name: "Antigravity (pid 5120)", cwd: "", pid: 5120, turn: nil)
        return BalancedGrid(minimumItemWidth: 320, spacing: 12) {
            ForEach([waitingSession, workingSession, readySession, running]) { LiveSessionCard(session: $0, now: noon) }
        }
        .padding(20)
        .background(HerdwayTheme.canvas)
        .environmentObject(AppModel())
        .environment(\.colorScheme, scheme)
        .preferredColorScheme(scheme)
    }

    @Test func theFourStatesOnLiveRuntime() throws {
        try renderForReview(cards(.light), size: NSSize(width: 1100, height: 420), name: "live-states-light")
        try renderForReview(cards(.dark), size: NSSize(width: 1100, height: 420), name: "live-states-dark")
    }

    /// The same sessions where the glance is: the menu bar panel, whose first line names what waits, and the
    /// Overview's Live card. `designModel()` is the fixture every other design render uses.
    @Test func theMenuPanelAndTheOverviewLeadWithWhatWaits() throws {
        // The design fixture's own evening (`reviewNow` in DesignReviewTests), so its quota readings are fresh.
        let reviewNow = Date(timeIntervalSince1970: 1_790_280_000)
        let host = LiveHostApp(pid: 600, name: "Ghostty", bundlePath: nil)
        var waitingSession = live(id: "w", turn: turn(.waiting, ago: 125, waitingFor: "permission prompt", at: reviewNow))
        waitingSession.hostApp = host
        waitingSession.contextTokens = 74_300
        var workingSession = live(.codex, id: "c", name: "Implement device flow for orbit login", cwd: "/Users/ana/code/orbit-cli",
                                  pid: nil, turn: turn(.working, ago: 370, at: reviewNow))
        workingSession.contextTokens = 23_300
        workingSession.contextWindow = 258_000
        var readySession = live(id: "r", name: "Fix one-cent drift in nightly balance job", cwd: "/Users/ana/code/ledger-api",
                                pid: 4243, turn: turn(.ready, ago: 185, ranFor: 845, at: reviewNow))
        readySession.contextTokens = 40_500
        var snapshot = RuntimeSnapshot()
        // Deliberately not in the order they are shown: what waits is listed first whatever the sampler's order.
        snapshot.liveSessions = [readySession, workingSession, waitingSession]
        snapshot.sampledAt = reviewNow
        for scheme in [ColorScheme.light, .dark] {
            let model = designModel()
            model.hostResolver = { $0 == 4242 ? host : nil }
            model.frontmostApp = { 999 }
            model.applyRuntime(snapshot, now: reviewNow)
            #expect(model.waitingForYou == ["atlas-web"])
            let name = scheme == .light ? "light" : "dark"
            let menu = MenuBarDashboard(now: reviewNow, openSection: { _ in }, openQuota: {}, rescan: {}, showingCacheInfo: .constant(false))
                .environmentObject(model).preferredColorScheme(scheme)
            try renderForReview(menu, size: NSSize(width: 392, height: 600), name: "live-menu-\(name)")
            let card = LiveNowCard().frame(width: 420, height: 250).padding(20).background(HerdwayTheme.canvas)
                .environmentObject(model).preferredColorScheme(scheme)
            try renderForReview(card, size: NSSize(width: 460, height: 290), name: "live-overview-card-\(name)")
        }
    }

    /// The menu bar icon with and without the dot, in the template and both tinted states.
    @Test func theMenuBarIconCarriesADotWhileASessionWaits() throws {
        let plain = MenuBarRing.image(remaining: 68, severity: .info)
        let dotted = MenuBarRing.image(remaining: 68, severity: .info, attention: true)
        #expect(plain.isTemplate && dotted.isTemplate)
        #expect(dotted.accessibilityDescription == "68% of the leading quota window left; a live session is waiting for you")
        #expect(plain.accessibilityDescription == "68% of the leading quota window left")
        // Two different pictures, and the plain one is unchanged by the other being drawn.
        #expect(plain.tiffRepresentation != dotted.tiffRepresentation)
        #expect(MenuBarRing.image(remaining: 68, severity: .info).tiffRepresentation == plain.tiffRepresentation)
        // A low window keeps its amber, dot or no dot.
        #expect(!MenuBarRing.image(remaining: 12, severity: .medium, attention: true).isTemplate)
        let row = HStack(spacing: 18) {
            ForEach(Array([(68.0, FindingSeverity.info, false), (68, .info, true), (15, .medium, true), (3, .high, true)].enumerated()), id: \.offset) { _, item in
                Image(nsImage: MenuBarRing.image(remaining: item.0, severity: item.1, attention: item.2))
            }
        }
        .padding(12).background(Color(nsColor: .windowBackgroundColor))
        try renderForReview(row, size: NSSize(width: 180, height: 44), name: "live-menubar-dot")
    }
}

// MARK: - What VoiceOver meets

/// The new surfaces walked as VoiceOver walks them, through the accessibility tree SwiftUI builds (`AXTree`):
/// every control says what it does, the state is one sentence, and the actions VoiceOver can take do what the
/// pointer does.
@MainActor
@Suite(.sandboxedWrites, .serialized)
struct LiveVoiceOverWalkTests {
    private func host<V: View>(_ view: V, size: NSSize) -> (NSWindow, NSView) {
        let (window, host) = RightClick.host(view, size: size)
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return (window, host)
    }

    /// Every control on the four live cards says what it does, each card reads as one sentence with its state, and
    /// VO-Space on the card's button brings the session's app forward as a click does.
    @Test func theLiveCardsSpeakTheirStateAndNameEveryControl() throws {
        let model = AppModel()
        var activated: [LiveHostApp] = []
        model.hostActivator = { activated.append($0); return true }
        let ghostty = LiveHostApp(pid: 600, name: "Ghostty", bundlePath: nil)
        var waiting = live(id: "w", turn: turn(.waiting, ago: 125, waitingFor: "permission prompt"))
        waiting.hostApp = ghostty
        let working = live(.codex, id: "c", name: "Implement device flow for orbit login", cwd: "/Users/ana/code/orbit-cli",
                           turn: turn(.working, ago: 370))
        let ready = live(id: "r", name: "Fix one-cent drift", cwd: "/Users/ana/code/ledger-api", turn: turn(.ready, ago: 185, ranFor: 845))
        let running = live(.antigravity, id: "g", name: "Antigravity (pid 5120)", cwd: "", pid: 5120, turn: nil)
        model.runtime.liveSessions = [waiting, working, ready, running]
        let view = VStack {
            HStack { LiveLegendButton() }
            ForEach([waiting, working, ready, running]) { LiveSessionCard(session: $0, now: noon) }
        }.environmentObject(model)
        let (window, root) = host(view, size: NSSize(width: 500, height: 1_200))
        defer { window.close() }

        let words = AXTree.words(in: root)
        for sentence in ["Investigate dashboard layout shift, Claude Code: Waiting for you, permission prompt, 2 min",
                         "Implement device flow for orbit login, Codex: Working, 6 min",
                         "Fix one-cent drift, Claude Code: Ready, 3 min, last turn 14 min",
                         "Antigravity (pid 5120), Antigravity: Running"] {
            #expect(words.contains(sentence), "VoiceOver does not read “\(sentence)”: \(words)")
        }
        // Never the agent's raw word.
        #expect(!words.contains { $0.localizedCaseInsensitiveContains("busy") || $0.localizedCaseInsensitiveContains("idle") })

        let controls = AXTree.controls(in: root)
        #expect(controls.map(\.words) == [["What the live states mean"], ["Open Ghostty, where Investigate dashboard layout shift is running"]])
        #expect(AXTree.press("Open Ghostty, where Investigate dashboard layout shift is running", in: root))
        #expect(activated == [ghostty])
    }

    /// The menu bar panel: its first line names what waits, and every control it offers has a name.
    @Test func theMenuPanelNamesWhatWaitsAndEveryControl() throws {
        let reviewNow = Date(timeIntervalSince1970: 1_790_280_000)
        let model = designModel()
        var waiting = live(id: "w", turn: turn(.waiting, ago: 125, waitingFor: "permission prompt", at: reviewNow))
        waiting.contextTokens = 74_300
        var snapshot = RuntimeSnapshot()
        snapshot.liveSessions = [waiting]
        snapshot.sampledAt = reviewNow
        model.frontmostApp = { 999 }
        model.applyRuntime(snapshot, now: reviewNow)
        let menu = MenuBarDashboard(now: reviewNow, openSection: { _ in }, openQuota: {}, rescan: {}, showingCacheInfo: .constant(false))
            .environmentObject(model)
        let (window, root) = host(menu, size: NSSize(width: 392, height: 640))
        defer { window.close() }
        let words = AXTree.words(in: root)
        #expect(words.contains { $0.contains("atlas-web is waiting for you") }, "\(words)")
        let unnamed = AXTree.controls(in: root).filter(\.words.isEmpty)
        #expect(unnamed.isEmpty, "controls VoiceOver can only call by their role: \(unnamed)")
    }

    /// Help ▸ What's New: each change's button names where it goes.
    @Test func whatsNewNamesWhereEachButtonGoes() throws {
        let (window, root) = host(WhatsNewView().environmentObject(AppModel()), size: NSSize(width: 560, height: 900))
        defer { window.close() }
        #expect(AXTree.controls(in: root).map(\.words) == WhatsNew.items.map { [$0.action + " →"] } + [["Done"]])
    }

    /// The divider between the Sessions table and the details is a slider to VoiceOver: it says where the division
    /// stands, and VO-arrows move it as a drag does. It was an element of unknown role that gave no value.
    @Test func theDividerIsASliderThatSaysWhereItStands() throws {
        final class Stored { var height: Double? }
        let stored = Stored()
        let binding = Binding<Double?>(get: { stored.height }, set: { stored.height = $0 })
        let panes = StackedPanes(bottomHeight: binding, showsBottom: true) { Color.clear } bottom: { Color.clear }
        let (window, root) = host(panes, size: NSSize(width: 600, height: 848))
        defer { window.close() }
        let label = StackedPaneMetrics.accessibilityLabel
        let before = try #require(AXTree.describe(label, in: root))
        #expect(before.role == "AXSlider")
        // 848 pt: the details take their default two fifths.
        #expect(before.value == "40 percent for the details")
        #expect(AXTree.adjust(label, up: true, in: root))
        let raised = try #require(stored.height)
        #expect(raised > 848 * 0.4 && raised <= 848 * 0.4 + 40, "one step is \(StackedPaneMetrics.accessibilityStep) pt: \(raised)")
        for _ in 0..<20 { _ = AXTree.adjust(label, up: false, in: root) }
        #expect(stored.height == 320, "down to the details' minimum and not past it: \(String(describing: stored.height))")
    }

    /// A container with no room to move the divider still lays out and still answers VoiceOver. The slider's range
    /// was empty there — at zero height on the first pass, or in a window too short for both minimums — and
    /// SwiftUI stopped the app.
    @Test(arguments: [0.0, 120.0, 400.0, 509.0])
    func aDividerWithNoRoomToMoveStillLaysOut(_ height: Double) throws {
        let panes = StackedPanes(bottomHeight: .constant(nil), showsBottom: true) { Color.clear } bottom: { Color.clear }
        let (window, root) = host(panes, size: NSSize(width: 600, height: height))
        defer { window.close() }
        if height > 0 { #expect(AXTree.describe(StackedPaneMetrics.accessibilityLabel, in: root)?.role == "AXSlider") }
    }
}

// MARK: - Hunt, 2026-10-04

@Suite struct LiveHuntTests {
    private func at(_ seconds: TimeInterval) -> Date { noon.addingTimeInterval(seconds) }
    private func run(_ timeline: [(at: TimeInterval, turn: LiveTurn)], until end: TimeInterval, step: TimeInterval = 2,
                     primed: Bool = true) -> [(at: TimeInterval, notice: LiveNotice)] {
        var watch = LiveWatch()
        if primed { watch = LiveNotifier.decide([], watch: watch, settings: .init(), now: at(-60)).watch }
        var out: [(TimeInterval, LiveNotice)] = []
        var t: TimeInterval = 0
        while t <= end {
            let sessions = timeline.last { $0.at <= t }.map { [live(turn: $0.turn)] } ?? []
            let decision = LiveNotifier.decide(sessions, watch: watch, settings: .init(), now: at(t))
            watch = decision.watch
            out += decision.deliver.map { (t, $0) }
            t += step
        }
        return out
    }

    /// `/model` closed and a prompt sent inside one sample: the turn's start was never recorded, so its end — ten
    /// minutes later — was never announced.
    @Test func aTurnPromptedWithinASampleOfClosingADialogIsAnnouncedWhenItEnds() {
        for step in [2.0, 30.0] {
            let said = run([(0, LiveTurn(phase: .ready, since: at(0))),
                            (10, LiveTurn(phase: .waiting, since: at(10), waitingFor: "dialog open")),
                            (13, LiveTurn(phase: .working, since: at(13))),
                            (613, LiveTurn(phase: .ready, since: at(613)))], until: 800, step: step)
            #expect(said.map(\.notice.kind) == [.finished], "step \(step)")
            #expect(said.first?.notice.body.contains("at least") == false, "the turn was seen starting")
        }
    }

    /// A dialog closed, a prompt sent and the agent's own question reached, all inside one sample: two waits in a row
    /// with a turn begun unseen between them. The turn's start was left empty, so its end was timed from the answer —
    /// here 100 s, under the threshold, and never announced.
    @Test func aQuestionThatFollowsADialogWithinOneSampleStartsATurn() {
        let said = run([(0, LiveTurn(phase: .ready, since: at(0))),
                        (10, LiveTurn(phase: .waiting, since: at(10), waitingFor: "dialog open")),
                        (11, LiveTurn(phase: .waiting, since: at(11), waitingFor: "permission prompt")),
                        (900, LiveTurn(phase: .working, since: at(900))),
                        (1000, LiveTurn(phase: .ready, since: at(1000)))], until: 1200)
        #expect(said.last?.notice.kind == .finished)
        #expect(said.last?.notice.body.contains("at least") == true, "its start was not seen")
    }

    /// The agent's question answered, the turn over, and the person's own dialog opened inside one sample: that
    /// dialog was not seen opening over work, and is not the agent waiting for anyone.
    @Test func aDialogThatFollowsAQuestionWithinOneSampleIsThePersonsOwn() {
        let said = run([(0, LiveTurn(phase: .working, since: at(0))),
                        (10, LiveTurn(phase: .waiting, since: at(10), waitingFor: "permission prompt")),
                        (13, LiveTurn(phase: .waiting, since: at(13), waitingFor: "dialog open")),
                        (400, LiveTurn(phase: .ready, since: at(400)))], until: 500)
        #expect(!said.contains { $0.notice.kind == .waiting && $0.notice.body.contains("dialog") })
    }

    /// A dialog this watch met already open may stand over a running turn: its end is announced, as a lower bound.
    @Test func aTurnFirstMetBehindADialogIsAnnouncedAsAtLeast() {
        let said = run([(0, LiveTurn(phase: .waiting, since: at(-100), waitingFor: "dialog open")),
                        (40, LiveTurn(phase: .working, since: at(40))),
                        (640, LiveTurn(phase: .ready, since: at(640)))], until: 800)
        #expect(said.map(\.notice.kind) == [.finished])
        #expect(said.first?.notice.body.contains("at least") == true)
    }

    /// Claude Code re-stamps busy after every answered prompt; the watch keeps the turn's start.
    @Test func theWatchKeepsTheTurnsStartThroughAWait() {
        var watch = LiveNotifier.decide([], watch: LiveWatch(), settings: .init(), now: at(-60)).watch
        for (t, turn) in [(0.0, LiveTurn(phase: .ready, since: at(0))), (10, LiveTurn(phase: .working, since: at(10))),
                          (600, LiveTurn(phase: .waiting, since: at(600), waitingFor: "permission prompt")),
                          (1210, LiveTurn(phase: .working, since: at(1210)))] {
            watch = LiveNotifier.decide([live(turn: turn)], watch: watch, settings: .init(), now: at(t)).watch
        }
        #expect(watch.workingSince(of: live(turn: nil).watchKey) == at(10))
    }

    @Test func claudesRateLimitIsNamedAsALimit() {
        #expect(LiveStateCopy.ending("rate_limit") == "turn ended: usage or rate limit reached")
        #expect(LiveStateCopy.ending("rate_limit_error") == "turn ended: rate limited")
    }

    @Test func aVersionSevenThreadIDCarriesItsCreationDay() {
        // codex-rs thread ids are UUIDv7: 0x01a0f60a5864 ms is 2026-10-01 05:57:48 UTC.
        let date = ProcessMonitor.uuidV7Date("01a0f60a-5864-7073-95fd-0e9249693f2b")
        #expect(date.map { abs($0.timeIntervalSince1970 - 1_790_834_268.26) < 1 } == true, "\(String(describing: date))")
        #expect(ProcessMonitor.uuidV7Date("6f1c2d3e-0000-4000-8000-0123456789ab") == nil)
        #expect(ProcessMonitor.uuidV7Date("nope") == nil)
    }
}

@Suite(.sandboxedWrites) struct ResumedCodexThreadTests {
    /// A thread resumed months after it was created writes to its creation day's rollout; the lock was taken today.
    @Test func aResumedThreadsRolloutIsFoundByItsIDsDay() throws {
        let home = TestSandbox.tempDirectory("codex-resumed")
        let id = "01a0f60a-5864-7073-95fd-0e9249693f2b"
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let folder = home.appending(path: "sessions/2026/10/01")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try #"{"type":"session_meta","payload":{"cwd":"/Users/ana/code/orbit-cli"}}"#.write(
            to: folder.appending(path: "rollout-2026-10-01T00-57-48-\(id).jsonl"), atomically: true, encoding: .utf8)
        let resumed = Date(timeIntervalSince1970: 1_790_834_268).addingTimeInterval(173 * 86_400)
        #expect(ProcessMonitor.findRollout(threadID: id, opened: resumed, home: home, calendar: utc)?.cwd == "/Users/ana/code/orbit-cli")
    }
}

extension LiveModelTests {
    /// Claude Code re-stamps busy after every answered prompt: the card read "Working · 5 s" for a turn twenty
    /// minutes old. The model writes the watch's start onto the session the screens draw.
    @Test func aClaudeTurnsWorkingTimeRunsFromItsStartThroughAWait() {
        let (model, _) = model()
        for (t, turn) in [(0.0, LiveTurn(phase: .ready, since: noon)),
                          (10, LiveTurn(phase: .working, since: noon.addingTimeInterval(10))),
                          (600, LiveTurn(phase: .waiting, since: noon.addingTimeInterval(600), waitingFor: "permission prompt")),
                          (1210, LiveTurn(phase: .working, since: noon.addingTimeInterval(1210)))] {
            let now = noon.addingTimeInterval(t)
            model.applyRuntime(snapshot([live(turn: turn)], at: now), now: now)
        }
        #expect(model.runtime.liveSessions.first?.turn?.since == noon.addingTimeInterval(10))
        #expect(model.runtime.liveSessions.first?.state == .working(since: noon.addingTimeInterval(10)))
    }
}
