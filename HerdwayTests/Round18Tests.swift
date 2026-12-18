import Foundation
import MemoPierKit
import Testing
@testable import Herdway

@Suite(.sandboxedWrites, .serialized)
struct Round18Tests {
    let now = Date(timeIntervalSince1970: 1_795_000_000)
    func session(_ id: String = "finished", agent: AgentKind = .codex, path: String = "/fixture/project", seconds: Double = 300, kind: TurnEnding.Kind = .finished) -> SessionRecord {
        var record = MemoryWorkflowTests().record(id, path: path, agent: agent, surface: agent == .codex ? .codexTerminal : .claudeTerminal, at: now.addingTimeInterval(-600))
        record.lastPromptAt = record.startedAt; record.lastTurnStartedAt = record.startedAt
        let ending = TurnEnding(kind: kind, at: record.startedAt!.addingTimeInterval(seconds), record: 5)
        if kind == .finished { record.finishedEnding = ending } else { record.endings = [ending] }
        record.endedAt = ending.at
        return record
    }
    func listed(_ records: [SessionRecord], reviews: [String: FindingReview] = [:], at: Date? = nil) -> [String] {
        NotFollowedUp.select(records, reviews: reviews, now: at ?? now).map(\.id)
    }
    @Test func everyConditionAddsAndRemovesAResultWithoutManualReview() {
        let base = session()
        #expect(listed([base]) == [base.id])
        var laterPrompt = base; laterPrompt.lastPromptAt = now
        #expect(listed([laterPrompt]).isEmpty)
        for agent in [AgentKind.codex, .claude] {
            var later = session("later", agent: agent, seconds: 60)
            later.startedAt = now.addingTimeInterval(-20); later.lastTurnStartedAt = later.startedAt
            later.finishedEnding = nil
            #expect(listed([base, later]).isEmpty)
        }
        #expect(listed([base], at: now.addingTimeInterval(72 * 3600 + 1)).isEmpty)
        #expect(listed([session(seconds: 60)]).isEmpty)
        #expect(listed([session(seconds: 60, kind: .limit)]).count == 1)
        #expect(listed([session(seconds: 60, kind: .error)]).count == 1)
        var unknown = base; unknown.finishedEnding = nil; unknown.endedAt = now.addingTimeInterval(-500)
        #expect(listed([unknown]).isEmpty)
        #expect(WorkNoteComposer.make(HandoffInputs(session: unknown), root: unknown.projectPath, state: "ended", filedAs: "started_here")["ending"]?["kind"] == .string("none"))
        #expect(NotFollowedUp.phrase(unknown) == "end not recorded")
    }
    @Test func anIdleProcessDoesNotHideItsResultButWorkingOrWaitingProcessesDo() {
        let base = session()
        var live = LiveSession(agent: base.agent, sessionId: base.sessionId, pid: 42, name: "Fixture", cwd: base.projectPath, status: "idle", startedAt: base.startedAt, isProcessAlive: true)
        live.turn = LiveTurn(phase: .ready, since: base.endedAt)
        #expect(NotFollowedUp.select([base], live: [live], now: now).count == 1)
        live.turn = LiveTurn(phase: .working, since: now)
        #expect(NotFollowedUp.select([base], live: [live], now: now).isEmpty)
        live.turn = LiveTurn(phase: .waiting, since: now, waitingFor: "permission prompt")
        #expect(NotFollowedUp.select([base], live: [live], now: now).isEmpty)
    }
    @Test func aNewRecordedTurnInvalidatesTheEarlierEndingWithoutALiveProcess() {
        for kind in [TurnEnding.Kind.finished, .limit, .error] {
            var resumed = session(kind: kind)
            resumed.lastTurnStartedAt = now.addingTimeInterval(-10)
            #expect(resumed.lastTurnEnding == nil)
            #expect(listed([resumed]).isEmpty)
            #expect(WorkNoteComposer.make(HandoffInputs(session: resumed), root: resumed.projectPath, state: "ended", filedAs: "started_here")["ending"]?["kind"] == .string("none"))
        }
    }
    @Test func worktreeFollowupNeedsNoMemorySetup() async throws {
        let (home, repo, client) = try MemoryWorkflowTests().fixture()
        let tree = repo.deletingLastPathComponent().appending(path: "linked")
        #expect(try Run.command("/usr/bin/git", ["-C", repo.path, "worktree", "add", "--detach", tree.path]).status == 0)
        let earlier = session(path: repo.path)
        var later = session("later", agent: .claude, path: tree.path)
        later.startedAt = now.addingTimeInterval(-10); later.finishedEnding = nil
        let scopes = try await client.sessionScopes(records: [earlier, later])
        #expect(scopes[repo.path]?.groupIdentity != nil)
        #expect(scopes[repo.path]?.groupKey == scopes[tree.path]?.groupKey)
        #expect(MemorySessionGrouping.records([earlier, later], path: repo.path, scopes: scopes).count == 2)
        #expect(MemorySessionGrouping.records([earlier, later], path: tree.path, scopes: scopes).count == 2)
        #expect(NotFollowedUp.select([earlier, later], scopes: scopes, now: now).isEmpty)
        #expect(MemoryPickups.continuityCounts([earlier, later], scopes: scopes, labels: MemoryLabels(), since: now.addingTimeInterval(-86400))["eligible_sessions"] == .number(1))
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Library/Application Support/MemoPierControl").path))
    }
    @Test func linkedWorktreesShareFollowupAndDismissalIsForExactlyOneTurn() throws {
        let original = session(), later = session("later", path: "/fixture/worktree", seconds: 60)
        var newer = later; newer.startedAt = now.addingTimeInterval(-20); newer.finishedEnding = nil
        let a = SessionMemoryScope(path: original.projectPath, groupIdentity: "common-git", enabled: false, readable: false)
        let b = SessionMemoryScope(path: newer.projectPath, groupIdentity: "common-git", enabled: false, readable: false)
        #expect(NotFollowedUp.select([original, newer], scopes: [original.projectPath: a, newer.projectPath: b], now: now).isEmpty)
        let review = FindingReview(severity: .info, reviewedAt: now)
        let reviews = [NotFollowedUp.key(original): review]
        #expect(listed([original], reviews: reviews).isEmpty)
        var next = original; next.finishedEnding?.at = now.addingTimeInterval(-1)
        #expect(listed([next], reviews: reviews).count == 1)
        let doctor = [DoctorFinding.uncommittedEditsPrefix + original.agent.rawValue + "." + original.sessionId: review]
        #expect(listed([original], reviews: doctor).isEmpty)
    }
    @Test func storedDismissalSurvivesRestartAndDoctorReconciliation() async throws {
        let original = session(), file = TestSandbox.tempDirectory("followup-persistence").appending(path: "reviews.json")
        let store = FindingReviewStore(file: file)
        let reviews = [NotFollowedUp.key(original): FindingReview(severity: .info, reviewedAt: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970)))]
        await store.save(reviews)
        let loaded = await FindingReviewStore(file: file).load()
        #expect(loaded == reviews)
        #expect(FindingReviews.reconciled(loaded, with: [], unreadablePaths: [], incompleteAgents: []) == reviews)
        #expect(listed([original], reviews: loaded).isEmpty)
    }
    @Test func positiveCodexEndingsNeedTheirOwnEvidence() {
        #expect(TurnEnding.codexComplete(["type": "task_complete"], at: now, line: 1)?.kind == .finished)
        #expect(TurnEnding.codexComplete(["type": "task_complete", "error": NSNull()], at: now, line: 1)?.kind == .finished)
        #expect(TurnEnding.codexComplete(["type": "task_complete", "error": ["message": "failed"]], at: now, line: 1)?.kind == .error)
        #expect(TurnEnding.codexComplete(["type": "task_started"], at: now, line: 1) == nil)
        #expect(TurnEnding.codexAborted(["type": "turn_aborted", "reason": "interrupted"], at: now, line: 1)?.kind == .stoppedByYou)
    }
    @Test func claudeEndTurnIsPositiveAndQuotedFailuresAreNotErrors() throws {
        let directory = TestSandbox.tempDirectory("finished-evidence")
        let file = directory.appending(path: "session.jsonl")
        let prompt: [String: Any] = ["type": "user", "sessionId": "fixture", "cwd": directory.path, "timestamp": "2026-11-14T12:00:00Z", "message": ["role": "user", "content": "Check fixture"]]
        func assistant(_ stop: String?) -> [String: Any] {
            var message: [String: Any] = ["role": "assistant", "model": "claude-sonnet-4-5", "content": [["type": "text", "text": "The file quoted exit code 1; the checks passed."]], "usage": ["input_tokens": 1, "output_tokens": 1]]
            if let stop { message["stop_reason"] = stop }
            return ["type": "assistant", "sessionId": "fixture", "timestamp": "2026-11-14T12:05:00Z", "message": message]
        }
        for stop in ["end_turn", "tool_use", nil] {
            let data = try [prompt, assistant(stop)].map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
            try data.write(to: file)
            let record = try #require(ClaudeTranscripts.parse(file))
            #expect(record.lastTurnEnding?.kind == (stop == "end_turn" ? .finished : nil))
            #expect(record.endings?.isEmpty == true)
            #expect(ProcessMonitor.conversationEnd(data).finished == (stop == "end_turn"))
        }
    }
    @Test func pickupChipRequiresACallInsteadOfTemporalProximity() {
        let earlier = session("earlier", agent: .claude)
        var receiving = session("receiving")
        receiving.startedAt = now.addingTimeInterval(-10)
        #expect(!SessionChip.pickups.matches(receiving))
        #expect(SessionChip.matching(.pickups, in: [earlier, receiving], roots: [:]).isEmpty)
        receiving.memoryCalls = [MemoryCall(id: "call", tool: "pickup", at: now, outcome: "found")]
        #expect(SessionChip.matching(.pickups, in: [earlier, receiving], roots: [:]) == [receiving.id])
    }

    @Test(arguments: [AgentKind.claude, .codex], [false, true])
    func resumedWorkStillCountsTheFinishedTurnInFollowupActivity(agent: AgentKind, hasReply: Bool) throws {
        let directory = TestSandbox.tempDirectory("resumed-followup")
        let file = directory.appending(path: "session.jsonl")
        let formatter = ISO8601DateFormatter()
        let start = now.addingTimeInterval(-600), end = now.addingTimeInterval(-300), resumed = now.addingTimeInterval(-10)
        func line(_ at: Date, _ type: String, _ content: [String: Any]) -> [String: Any] {
            var value: [String: Any] = ["type": type, "timestamp": formatter.string(from: at)]
            value.merge(content) { _, new in new }
            return value
        }
        var lines: [[String: Any]]
        if agent == .claude {
            func prompt(_ at: Date) -> [String: Any] {
                line(at, "user", ["sessionId": "fixture", "cwd": directory.path, "entrypoint": "cli", "message": ["role": "user", "content": "Check fixture"]])
            }
            lines = [prompt(start), line(end, "assistant", ["sessionId": "fixture", "message": ["role": "assistant", "model": "claude-sonnet-4-5", "stop_reason": "end_turn", "content": [["type": "text", "text": "Finished fixture"]], "usage": ["input_tokens": 1, "output_tokens": 1]]]), prompt(resumed)]
            if hasReply { lines.append(line(resumed, "assistant", ["sessionId": "fixture", "message": ["role": "assistant", "model": "claude-sonnet-4-5", "stop_reason": "tool_use", "content": [["type": "text", "text": "Continuing fixture"]]]])) }
        } else {
            lines = [line(start, "event_msg", ["payload": ["type": "task_started"]]),
                     line(start, "event_msg", ["payload": ["type": "user_message", "message": "Check fixture"]]),
                     line(end, "event_msg", ["payload": ["type": "task_complete"]]),
                     line(resumed, "event_msg", ["payload": ["type": "task_started"]]),
                     line(resumed, "event_msg", ["payload": ["type": "user_message", "message": "Continue fixture"]])]
            if hasReply { lines.append(line(resumed, "response_item", ["payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Continuing fixture"]]]])) }
        }
        try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n").appending("\n").write(to: file, atomically: true, encoding: .utf8)
        var row: SessionRecord
        if agent == .claude {
            row = try #require(ClaudeTranscripts.parse(file))
        } else {
            let thread = CodexSessions.Thread(id: "fixture", rolloutPath: file.path, createdAt: start, updatedAt: resumed, cwd: directory.path,
                title: "Fixture", tokensUsed: 0, model: nil, gitBranch: nil, cliVersion: nil, firstUserMessage: "Check fixture", archived: false, isSubagent: false, source: "cli")
            row = try #require(CodexSessions.indexed(thread, readInFull: true).record)
        }
        row.hostSurface = agent == .claude ? .claudeTerminal : .codexTerminal
        #expect(row.lastTurnEnding == nil)
        #expect(listed([row]).isEmpty)
        let activity = NotFollowedUp.activity([row], scopes: [:], labels: MemoryLabels(), since: start, now: now)
        #expect(activity["results_by_day"]?.object?.values.reduce(0) { $0 + ($1.number ?? 0) } == 1)
        #expect(activity["followed_up"] == .number(1))
        #expect(activity["within_72_hours"] == .number(0))
    }
}
