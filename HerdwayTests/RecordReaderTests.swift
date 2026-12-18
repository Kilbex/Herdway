import Foundation
import Testing
@testable import Herdway

/// The readers (RECORD_PLAN T89–T95): a Claude Code transcript and Codex rollouts through `ClaudeTranscripts.parse` and
/// `CodexSessions.indexed`, with every record kind the plan reads, the history a branch or a spawned child copies in, a
/// rollout read from its tail — and the cache, which holds no command line and no sentence (§3 rule 4).
@Suite(.sandboxedWrites)
struct RecordReaderTests {
    private func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
    private func stamp(_ minute: Int) -> String { String(format: "2026-10-08T14:%02d:00.000Z", minute) }
    private func usage(_ input: Int = 1000) -> [String: Any] {
        ["input_tokens": input, "output_tokens": 50, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0]
    }
    private func assistant(_ minute: Int, request: String, bash: (id: String, command: String)? = nil, cwd: String = "/code/app") -> [String: Any] {
        var content: [[String: Any]] = [["type": "text", "text": "Working on it."]]
        if let bash { content.append(["type": "tool_use", "id": bash.id, "name": "Bash", "input": ["command": bash.command]]) }
        return ["type": "assistant", "parentUuid": "p", "uuid": "a\(minute)", "requestId": request, "cwd": cwd, "sessionId": "s1",
                "version": "2.1.294", "timestamp": stamp(minute),
                "message": ["model": "claude-opus-5", "id": "m-\(request)", "stop_reason": "tool_use", "usage": usage(), "content": content]]
    }
    private func result(_ minute: Int, id: String, decision: [String: Any]?, error: String? = nil, denial: String? = nil) -> [String: Any] {
        var block: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": error ?? "ok"]
        if error != nil { block["is_error"] = true }
        var r: [String: Any] = ["type": "user", "parentUuid": "p", "uuid": "r\(minute)", "sessionId": "s1", "timestamp": stamp(minute),
                                "toolUseResult": error.map { "Error: \($0)" } ?? ["stdout": "ok"],
                                "message": ["role": "user", "content": [block]]]
        if let decision { r["permissionDecision"] = decision }
        if let denial { r["toolDenialKind"] = denial }
        return r
    }

    private var claudeTranscript: [String] {
        [
            // History `/branch` copied in from another session: never this session's ending.
            line(["type": "assistant", "parentUuid": "p", "isApiErrorMessage": true, "error": "server_error", "timestamp": stamp(0),
                  "forkedFrom": ["sessionId": "src", "messageUuid": "m0"],
                  "message": ["model": "<synthetic>", "content": [["type": "text", "text": "API Error: Connection lost mid-response. The response above may be incomplete."]]]]),
            line(["type": "permission-mode", "permissionMode": "default", "sessionId": "s1"]),
            line(["type": "attachment", "parentUuid": "p", "timestamp": stamp(1),
                  "attachment": ["type": "deferred_tools_delta", "addedNames": ["mcp__github__search", "WebFetch"], "addedLines": ["mcp__github__search", "WebFetch"]]]),
            line(["type": "user", "parentUuid": "p", "uuid": "u1", "permissionMode": "default", "cwd": "/code/app", "sessionId": "s1",
                  "version": "2.1.294", "timestamp": stamp(2), "message": ["role": "user", "content": "run the tests"]]),
            line(assistant(3, request: "r1", bash: ("t1", "rm -rf build && npm test"))),
            line(result(4, id: "t1", decision: ["decision": "accept", "source": "user_temporary"])),
            // An announcement after the first request is tool search loading, not what the session began with.
            line(["type": "attachment", "parentUuid": "p", "timestamp": stamp(4),
                  "attachment": ["type": "deferred_tools_delta", "addedNames": ["LateTool"]]]),
            line(assistant(5, request: "r2", bash: ("t2", "git push --force origin main"))),
            line(result(6, id: "t2", decision: ["decision": "accept", "source": "config", "reasonType": "rule"])),
            line(assistant(7, request: "r3", bash: ("t3", "grep -r \"rm -rf\" ."))),
            line(result(8, id: "t3", decision: ["decision": "reject", "source": "user_reject"],
                        error: "The user doesn't want to proceed with this tool use. The tool use was rejected.", denial: "user-rejected")),
            line(["type": "assistant", "parentUuid": "p", "isApiErrorMessage": true, "error": "rate_limit", "timestamp": stamp(9),
                  "quotaLimits": ["status": "rejected", "resetsAt": 1_791_489_600, "rateLimitType": "five_hour"],
                  "message": ["model": "<synthetic>", "usage": usage(0),
                              "content": [["type": "text", "text": "You've hit your session limit · resets 2:20am (America/New_York)"]]]]),
            line(["type": "system", "subtype": "informational", "parentUuid": "p", "timestamp": stamp(10),
                  "content": "Usage limit reached · continuing automatically at 2:20am · esc to cancel"]),
            line(["type": "system", "subtype": "informational", "parentUuid": "p", "timestamp": stamp(11), "content": "Usage limit reset · continuing automatically"]),
            line(["type": "user", "parentUuid": "p", "uuid": "u2", "timestamp": stamp(12),
                  "message": ["role": "user", "content": [["type": "text", "text": "[Request interrupted by user]"]]]]),
            line(["type": "system", "subtype": "compact_boundary", "parentUuid": "p", "timestamp": stamp(13),
                  "compactMetadata": ["trigger": "auto", "durationMs": 95_000, "preTokens": 180_000, "postTokens": 16_000, "cumulativeDroppedTokens": 164_000]]),
            line(["type": "assistant", "parentUuid": "p", "isApiErrorMessage": true, "error": "server_error", "timestamp": stamp(14),
                  "message": ["model": "<synthetic>", "content": [["type": "text", "text": "API Error: Connection lost mid-response. The response above may be incomplete."]]]]),
            line(["type": "cost-state", "totalCostUSD": 1.5, "totalAPIDuration": 1_000, "totalAPIDurationWithoutRetries": 1_000,
                  "modelUsage": [:] as [String: Any]]),
            line(["type": "permission-mode", "permissionMode": "bypassPermissions", "sessionId": "s1"]),
            line(["type": "cost-state", "totalCostUSD": 4.2, "totalAPIDuration": 2_460_000, "totalAPIDurationWithoutRetries": 2_100_000,
                  "totalLinesAdded": 980, "totalLinesRemoved": 260, "hasUnknownModelCost": true,
                  "modelUsage": ["claude-opus-5": ["inputTokens": 100, "outputTokens": 10, "cacheReadInputTokens": 0,
                                                   "cacheCreationInputTokens": 0, "webSearchRequests": 12, "costUSD": 4.2]]]),
        ]
    }

    @Test func aClaudeTranscriptsEndingsPromptsCommandsAndLostTime() throws {
        let url = SaidFixtures.write(claudeTranscript, "s1.jsonl", in: TestSandbox.tempDirectory("record-claude"))
        let r = try #require(ClaudeTranscripts.parse(url))
        let endings = try #require(r.endings)
        #expect(endings.map(\.kind) == [.limit, .stoppedByYou, .lostConnection], "the branch's copied error is not this session's")
        #expect(endings[0].window == .session && endings[0].resetsAt == Date(timeIntervalSince1970: 1_791_489_600))
        #expect(endings[0].autoContinue == .resumed && endings[0].record == 12)
        #expect(endings[2].sentence == .connectionLost)
        #expect(r.permissionModes == ["bypassPermissions", "default"])
        let p = try #require(r.prompts)
        #expect(p.allowOnce == 1 && p.deniedByYou == 1 && p.byRules == 1 && p.answeredByYou == 2 && p.total == 3)
        #expect(p.denialKinds == ["user-rejected": 1] && p.denialResults == 1)
        #expect(p.approvedPrefixes == ["rm": 1, "npm test": 1], "Claude Code's own prefix rule for each part")
        #expect(p.refusedPrefixes == [:], "grep runs without asking when read-only, so Claude Code would save no rule for it")
        #expect(r.commandCounts == ["recursiveDelete": 1, "gitPushForce": 1], "the grep that quotes rm -rf runs none")
        let notes = try #require(r.commandNotes)
        #expect(notes.map(\.kind) == [.recursiveDelete, .gitPushForce])
        #expect(notes[0].places == [.insideProject] && notes[0].record == 5)
        #expect(notes[0].allowedBy?.phrase == "allowed by you (allow once)")
        #expect(notes[1].allowedBy?.phrase == "allowed by your rules")
        #expect(r.compactions?.count == 1 && r.compactions?.first?.durationMs == 95_000)
        #expect(r.apiMs == 2_460_000 && r.apiWithoutRetriesMs == 2_100_000, "the last cost-state wins")
        #expect(r.linesAdded == 980 && r.linesRemoved == 260 && r.webSearches == 12 && r.vendorCostPartial == true)
        #expect(r.deferredTools?.deferred == ["mcp__github__search", "WebFetch"], "only what was announced before the first request")
        #expect(LostTimeCopy.retries(apiMs: r.apiMs, withoutRetriesMs: r.apiWithoutRetriesMs) == "Retries 6 min of 41 min API time")
        #expect(LostTimeCopy.compactions(r.compactions ?? [], agent: .claude) == "compacted once (auto), 95 s; kept 16.0K of 180K")

        // What the inspector reads back: the agent's own sentence and the command, from the transcript, by line.
        let words = RecordWords.load(r, positions: RecordWords.positions(for: r))
        #expect(words.sentences[endings[2].record]?.hasPrefix("API Error: Connection lost") == true)
        #expect(words.commands[5] == ["rm -rf build && npm test"])
        #expect(words.targets(of: .recursiveDelete, at: 5, session: r).map(\.text) == ["build"])
    }

    @Test func anOlderBuildRecordsNoDecisionsButItsRefusals() throws {
        let lines = [
            line(assistant(1, request: "r1", bash: ("t1", "npm test"))),
            line(result(2, id: "t1", decision: nil, error: "The user doesn't want to proceed with this tool use.", denial: "user-rejected")),
        ]
        let r = try #require(ClaudeTranscripts.parse(SaidFixtures.write(lines, "old.jsonl", in: TestSandbox.tempDirectory("record-old"))))
        #expect(r.prompts?.total == 0 && r.prompts?.deniedAtPrompt == 1)
        var older = r
        older.cliVersion = "2.1.280"
        #expect(RecordCopy.promptLines(older) == ["Not recorded by Claude Code 2.1.280; it records who answered each prompt from 2.1.294.",
                                                  "Claude Code recorded that you refused 1 tool call at the prompt."])
        let plain = try #require(ClaudeTranscripts.parse(SaidFixtures.write([line(assistant(1, request: "r1"))], "plain.jsonl",
                                                                             in: TestSandbox.tempDirectory("record-plain"))))
        #expect(plain.prompts == nil, "no decision and no refusal: not recorded, never zero")
        #expect(plain.endings == [] && plain.commandCounts == [:], "read, and nothing found")
    }

    // MARK: Codex

    private func codexLines(items: Bool) -> [String] {
        var out = [
            #"{"timestamp":"2026-10-08T10:00:00.000Z","type":"session_meta","payload":{"id":"cx","cwd":"/code/app","timestamp":"2026-10-08T10:00:00.000Z","cli_version":"0.160.1"}}"#,
            #"{"timestamp":"2026-10-08T10:00:01.000Z","type":"turn_context","payload":{"model":"gpt-6-sol","effort":"high"}}"#,
            #"{"timestamp":"2026-10-08T10:00:02.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}"#,
            #"{"timestamp":"2026-10-08T10:00:03.000Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"c1","arguments":"{\"cmd\":\"git push -f\",\"workdir\":\"/code/app\"}"}}"#,
            #"{"timestamp":"2026-10-08T10:00:04.000Z","type":"response_item","payload":{"type":"custom_tool_call","name":"exec","call_id":"c2","input":"const r = await tools.exec_command({cmd: \"kill -9 4242\"});\ntext(r)"}}"#,
        ]
        if items {
            out += [
                #"{"timestamp":"2026-10-08T10:00:05.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"call_c1","process_id":"1","command":["/bin/zsh","-lc","git push -f"],"cwd":"/code/app","parsed_cmd":[],"source":"unified_exec_startup","status":"completed","aggregated_output":"ok","exit_code":0}}}"#,
                #"{"timestamp":"2026-10-08T10:00:06.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"exec-2","process_id":"2","command":["/bin/zsh","-lc","rm -rf dist"],"cwd":"/code/app/web","parsed_cmd":[],"source":"unified_exec_startup","status":"completed","aggregated_output":"","exit_code":0}}}"#,
            ]
        }
        out += [
            #"{"timestamp":"2026-10-08T10:01:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100000,"cached_input_tokens":80000,"output_tokens":2000,"reasoning_output_tokens":500,"total_tokens":102000},"last_token_usage":{"input_tokens":100000,"cached_input_tokens":80000,"output_tokens":2000}}}}"#,
            #"{"timestamp":"2026-10-08T10:02:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","error":{"codex_error_info":"usage_limit_exceeded","message":"You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits or try again at Oct 8th, 2026 3:05 PM."}}}"#,
            #"{"timestamp":"2026-10-08T10:03:00.000Z","type":"compacted","payload":{"message":"","window_number":2,"compaction_response_id":"resp_9","latest_token_usage_record":{"response_id":"resp_9","usage":{"input_tokens":50000,"cached_input_tokens":40000,"output_tokens":3000,"reasoning_output_tokens":1000,"total_tokens":53000}}}}"#,
            #"{"timestamp":"2026-10-08T10:04:00.000Z","type":"compacted","payload":{"message":"a local summary","window_number":3,"compaction_response_id":null,"latest_token_usage_record":{"response_id":"resp_10","usage":{"input_tokens":7000,"cached_input_tokens":0,"output_tokens":700,"total_tokens":7700}}}}"#,
            #"{"timestamp":"2026-10-08T10:05:00.000Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"t2","reason":"interrupted","duration_ms":3000}}"#,
            #"{"timestamp":"2026-10-08T10:06:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t3","error":{"codex_error_info":{"http_connection_failed":{"http_status_code":null}},"message":"connection failed"}}}"#,
        ]
        return out
    }

    private func thread(_ lines: [String], id: String = "cx") throws -> CodexSessions.Thread {
        let f = SaidFixtures.write(lines, "rollout-2026-10-08T10-00-00-\(id).jsonl", in: TestSandbox.tempDirectory("record-codex"))
        return CodexSessions.Thread(id: id, rolloutPath: f.path, createdAt: Date(), updatedAt: Date(), cwd: "/code/app", title: "t",
                                    tokensUsed: 0, model: "gpt-6-sol", gitBranch: nil, cliVersion: "0.160.1", firstUserMessage: "",
                                    archived: false, isSubagent: false, source: "cli")
    }

    @Test func workNoteCountsCompletedShellExecutionsOnceInCodeMode() throws {
        func execution(_ id: String, _ status: String) -> String {
            line(["type": "event_msg", "payload": ["type": "item_completed",
                  "item": ["type": "CommandExecution", "id": id, "command": ["pwd"], "status": status]]])
        }
        let calls = [
            line(["type": "response_item", "payload": ["type": "custom_tool_call", "name": "exec", "input": "text(42)"]]),
            line(["type": "response_item", "payload": ["type": "function_call", "name": "exec_command", "arguments": #"{"cmd":"pwd"}"#]])
        ]
        let events = [execution("one", "completed"), execution("two", "failed"), execution("two", "failed"),
                      execution("three", "declined"), execution("four", "completed")]
        let fixture = try thread(calls + events)
        let session = try #require(CodexSessions.indexed(fixture, readInFull: true).record)
        let note = WorkNoteComposer.make(HandoffInputs(session: session), root: session.projectPath, state: "ended", filedAs: "started_here")
        #expect(note["commands"]?["run"]?.number == 3)
        #expect(note["commands"]?["failed"]?.number == 1)
    }

    @Test func aCodexRolloutsEndingsCommandsAndCompactions() throws {
        let r = try #require(CodexSessions.indexed(try thread(codexLines(items: true)), readInFull: true).record)
        let endings = try #require(r.endings)
        #expect(endings.map(\.kind) == [.limit, .stoppedByYou, .couldNotConnect])
        #expect(endings[0].resetText == "Oct 8th, 2026 3:05 PM" && endings[0].resetsAt != nil)
        #expect(endings[2].code == "http_connection_failed")
        // Items say what ran; the direct call has an item of its own and is not counted twice, and the JavaScript's literal
        // is only a name where items exist.
        #expect(r.commandCounts == ["gitPushForce": 1, "recursiveDelete": 1])
        #expect(r.commandNotes?.first { $0.kind == .recursiveDelete }?.places == [.insideProject], "placed from the item's own cwd")
        #expect(r.commandNotes?.allSatisfy { !$0.named } == true)
        #expect(r.compactions?.count == 2)
        // Only the remote compaction's usage is added: the local one is already in the counter.
        let part = try #require(r.compactionUsage)
        #expect(part.input == 10_000 && part.cacheRead == 40_000 && part.output == 3_000 && part.reasoning == 1_000)
        #expect(r.usage.input == 20_000 + 10_000 && r.usage.cacheRead == 80_000 + 40_000 && r.usage.output == 2_000 + 3_000)
        #expect(RecordCopy.compactionPart(r) == "including 2 compactions, 53.0K tokens")
        #expect(LostTimeCopy.compactions(r.compactions ?? [], agent: .codex) == "compacted 2 times, length not recorded by Codex")
    }

    @Test func aRolloutWithoutItemsCountsItsCallsAndNamesItsJavaScript() throws {
        let r = try #require(CodexSessions.indexed(try thread(codexLines(items: false), id: "old"), readInFull: true).record)
        #expect(r.commandCounts == ["gitPushForce": 1, "processKill": 1])
        #expect(r.commandNotes?.first { $0.kind == .processKill }?.named == true, "named in the tool input")
        #expect(r.commandNotes?.first { $0.kind == .gitPushForce }?.named == false)
    }

    @Test func aSpawnedChildsReplayedHistoryIsTheParents() throws {
        let lines = [
            #"{"timestamp":"2026-10-08T11:00:00.000Z","type":"session_meta","payload":{"id":"kid","parent_thread_id":"cx","cwd":"/code/app","timestamp":"2026-10-08T11:00:00.000Z"}}"#,
            #"{"timestamp":"2026-10-08T11:00:00.500Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"p1","error":{"codex_error_info":"server_overloaded","message":"Selected model is at capacity."}}}"#,
            #"{"timestamp":"2026-10-08T11:00:00.600Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"exec-p","command":["/bin/zsh","-lc","rm -rf old"],"cwd":"/code/app","status":"completed"}}}"#,
            #"{"timestamp":"2026-10-08T11:00:00.700Z","type":"inter_agent_communication_metadata","payload":{}}"#,
            #"{"timestamp":"2026-10-08T11:00:30.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"exec-k","command":["/bin/zsh","-lc","sudo ls"],"cwd":"/code/app","status":"completed"}}}"#,
        ]
        let r = try #require(CodexSessions.indexed(try thread(lines, id: "kid"), readInFull: true).record)
        #expect(r.endings == [], "the parent's ended turn, replayed")
        #expect(r.commandCounts == ["sudo": 1], "the parent's delete, replayed, is not the child's")
    }

    /// The parent's compaction and its pre-0.149 calls, replayed into a spawned child, are the parent's (mutation check,
    /// 2026-10-09).
    @Test func aChildsReplayedCompactionAndCallsAreTheParents() throws {
        let lines = [
            #"{"timestamp":"2026-10-08T11:00:00.000Z","type":"session_meta","payload":{"id":"kid3","parent_thread_id":"cx","cwd":"/code/app","timestamp":"2026-10-08T11:00:00.000Z","cli_version":"0.146.0"}}"#,
            #"{"timestamp":"2026-10-08T11:00:00.400Z","type":"compacted","payload":{"message":"","window_number":2,"compaction_response_id":"resp_p","latest_token_usage_record":{"response_id":"resp_p","usage":{"input_tokens":5000,"cached_input_tokens":0,"output_tokens":100,"reasoning_output_tokens":0,"total_tokens":5100}}}}"#,
            #"{"timestamp":"2026-10-08T11:00:00.500Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"cp","arguments":"{\"cmd\":\"rm -rf old\"}"}}"#,
            #"{"timestamp":"2026-10-08T11:00:30.000Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"ck","arguments":"{\"cmd\":\"sudo ls\"}"}}"#,
        ]
        let r = try #require(CodexSessions.indexed(try thread(lines, id: "kid3"), readInFull: true).record)
        #expect(r.compactions == [] && r.compactionUsage == nil, "the parent's compaction, replayed")
        #expect(r.commandCounts == ["sudo": 1], "the parent's call, replayed, is not the child's")
    }

    @Test func aRolloutReadFromItsTailIsNotRead() throws {
        let r = try #require(CodexSessions.indexed(try thread(codexLines(items: true), id: "tail"), readInFull: false).record)
        #expect(r.endings == nil && r.commandNotes == nil && r.commandCounts == nil && r.compactions == nil && r.compactionUsage == nil)
        #expect(RecordCopy.endedCell(r).text == "—")
        #expect(RecordCopy.compactionPart(r) == "· compactions not read (read from the rollout's end)", "not read is not none")
    }

    /// RECORD_PLAN §3 rule 4 and T91's acceptance: the written cache holds no command line, no error sentence and no
    /// prompt — the kinds, counts, places and offsets only.
    @Test func theCacheHoldsNoCommandLineAndNoSentence() throws {
        let claude = try #require(ClaudeTranscripts.parse(SaidFixtures.write(claudeTranscript, "s1.jsonl", in: TestSandbox.tempDirectory("record-cache"))))
        let codex = try #require(CodexSessions.indexed(try thread(codexLines(items: true), id: "cache"), readInFull: true).record)
        var index = SessionIndex()
        index.sessions = [claude, codex]
        let data = try #require(SessionIndexer.encodeCache(index))
        let text = String(decoding: data, as: UTF8.self)
        for fragment in ["rm -rf build", "git push --force origin main", "grep -r", "rm -rf dist", "kill -9 4242",
                         "Connection lost mid-response", "hit your session limit", "continuing automatically"] {
            #expect(!text.contains(fragment), "the cache holds “\(fragment)”")
        }
        // What it does hold decodes back to the same records.
        let back = try JSONDecoder().decode(SessionIndex.self, from: data)
        #expect(back.sessions.map(\.endings) == [claude.endings, codex.endings])
        #expect(back.sessions.map(\.commandNotes) == [claude.commandNotes, codex.commandNotes])
    }

    /// Claude Code's continue-at-reset belongs to the limit it follows, not to whatever ended last (mutation check,
    /// 2026-10-09).
    @Test func continueAtResetLandsOnTheLimitItFollows() throws {
        let lines = [
            line(assistant(0, request: "r0")),
            line(["type": "assistant", "parentUuid": "p", "isApiErrorMessage": true, "error": "rate_limit", "timestamp": stamp(1),
                  "message": ["model": "<synthetic>", "content": [["type": "text", "text": "You've hit your session limit · resets 2:20am (America/New_York)"]]]]),
            line(["type": "assistant", "parentUuid": "p", "isApiErrorMessage": true, "error": "server_error", "timestamp": stamp(2),
                  "message": ["model": "<synthetic>", "content": [["type": "text", "text": "API Error: Connection lost mid-response. The response above may be incomplete."]]]]),
            line(["type": "system", "subtype": "informational", "parentUuid": "p", "timestamp": stamp(3),
                  "content": "Usage limit reached · continuing automatically at 2:20am · esc to cancel"]),
        ]
        let r = try #require(ClaudeTranscripts.parse(SaidFixtures.write(lines, "auto.jsonl", in: TestSandbox.tempDirectory("record-auto"))))
        let endings = try #require(r.endings)
        #expect(endings.map(\.kind) == [.limit, .lostConnection])
        #expect(endings[0].autoContinue == .armed && endings[1].autoContinue == nil)
    }

    /// A spawned child with no `inter_agent_communication_metadata`: the replayed history ends `replayWindow` after
    /// `session_meta`, and the child's own ending after it counts.
    @Test func aChildsOwnEndingAfterTheReplayWindowCounts() throws {
        let lines = [
            #"{"timestamp":"2026-10-08T11:00:00.000Z","type":"session_meta","payload":{"id":"kid2","parent_thread_id":"cx","cwd":"/code/app","timestamp":"2026-10-08T11:00:00.000Z"}}"#,
            #"{"timestamp":"2026-10-08T11:00:00.500Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"p1","error":{"codex_error_info":"server_overloaded","message":"Selected model is at capacity."}}}"#,
            #"{"timestamp":"2026-10-08T11:00:30.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"k1","error":{"codex_error_info":"usage_limit_exceeded","message":"You've hit your usage limit."}}}"#,
        ]
        let r = try #require(CodexSessions.indexed(try thread(lines, id: "kid2"), readInFull: true).record)
        #expect(r.endings?.map(\.kind) == [.limit], "the parent's replayed ending is not the child's; its own is")
    }

    // MARK: The independent review's findings (2026-10-09), each failing before its fix

    /// A compaction Codex ran itself (`compact.rs`) is in its running total already — a counter whose last usage is the
    /// compaction's own comes first — though its record names its response like a server-side one's.
    @Test func aLocalCompactionIsCountedOnce() throws {
        let lines = [
            #"{"timestamp":"2026-10-08T10:00:00.000Z","type":"session_meta","payload":{"id":"lc","cwd":"/code/app","timestamp":"2026-10-08T10:00:00.000Z","cli_version":"0.155.0-alpha.9"}}"#,
            #"{"timestamp":"2026-10-08T10:00:01.000Z","type":"turn_context","payload":{"model":"gpt-6-sol"}}"#,
            #"{"timestamp":"2026-10-08T10:01:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100000,"cached_input_tokens":80000,"output_tokens":2000,"reasoning_output_tokens":0,"total_tokens":102000},"last_token_usage":{"input_tokens":100000,"cached_input_tokens":80000,"output_tokens":2000,"reasoning_output_tokens":0,"total_tokens":102000}}}}"#,
            #"{"timestamp":"2026-10-08T10:02:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":107000,"cached_input_tokens":80000,"output_tokens":2700,"reasoning_output_tokens":0,"total_tokens":109700},"last_token_usage":{"input_tokens":7000,"cached_input_tokens":0,"output_tokens":700,"reasoning_output_tokens":0,"total_tokens":7700}}}}"#,
            #"{"timestamp":"2026-10-08T10:02:01.000Z","type":"compacted","payload":{"message":"summary","window_number":2,"compaction_response_id":"resp_local","latest_token_usage_record":{"response_id":"resp_local","usage":{"input_tokens":7000,"cached_input_tokens":0,"output_tokens":700,"reasoning_output_tokens":0,"total_tokens":7700}}}}"#,
        ]
        let r = try #require(CodexSessions.indexed(try thread(lines, id: "lc"), readInFull: true).record)
        #expect(r.usage.input == 27_000 && r.usage.output == 2_700, "107,000 input less 80,000 cached, as Codex counted them")
        #expect(r.compactionUsage == nil && r.compactions?.count == 1, "counted once, by Codex")
    }

    /// A build that records decisions, in a session that made no tool call, has none — not "not recorded by 2.1.294".
    @Test func aRecordingBuildWithNoToolCallSaysSo() throws {
        for version in ["2.1.294", "2.1.300"] {
            var a = assistant(2, request: "r1"); a["version"] = version
            let lines = [line(["type": "user", "parentUuid": "p", "uuid": "u1", "permissionMode": "default", "cwd": "/code/app", "sessionId": "s1",
                               "version": version, "timestamp": stamp(1), "message": ["role": "user", "content": "what does this function do?"]]),
                         line(a)]
            let r = try #require(ClaudeTranscripts.parse(SaidFixtures.write(lines, "chat-\(version).jsonl", in: TestSandbox.tempDirectory("record-chat"))))
            #expect(r.prompts == nil)
            #expect(RecordCopy.promptLines(r) == ["No prompts: this session made no tool calls."], "\(version)")
        }
    }

    /// A token passed in an assignment never reaches the session cache: the prefix keeps only plain assignments.
    @Test func aTokenInAnAssignmentStaysOutOfTheCache() throws {
        let lines = [
            line(assistant(2, request: "r1", bash: ("t1", "GITHUB_TOKEN=ghp_R3v13wS3cr3t gh pr create --fill"))),
            line(result(3, id: "t1", decision: ["decision": "accept", "source": "user_temporary"])),
        ]
        let r = try #require(ClaudeTranscripts.parse(SaidFixtures.write(lines, "token.jsonl", in: TestSandbox.tempDirectory("record-token"))))
        #expect(r.prompts?.allowOnce == 1 && r.prompts?.approvedPrefixes == [:], "the prompt counts, under no rule")
        var index = SessionIndex()
        index.sessions = [r]
        let text = String(decoding: try #require(SessionIndexer.encodeCache(index)), as: UTF8.self)
        #expect(text.range(of: "ghp_R3v13wS3cr3t") == nil)
        #expect(PromptPrefix.rules(for: "NODE_ENV=test npm test") == ["NODE_ENV=test npm test"], "a plain one stays, as Claude Code saves it")
        #expect(PromptPrefix.rules(for: "API_KEY=abc npm test").isEmpty && PromptPrefix.rules(for: "DATABASE_URL=postgres://u:p@h/db npm test").isEmpty)
    }

    /// codex-rs writes an item's `cwd` as a `file:` URI; its targets are placed from the folder it names (the independent
    /// review, 2026-10-09: read as written, every one was placed outside the project).
    @Test func aCodexItemsFileURIFolderPlacesItsTargets() throws {
        let lines = [
            #"{"timestamp":"2026-10-08T10:00:00.000Z","type":"session_meta","payload":{"id":"uri","cwd":"/code/app","timestamp":"2026-10-08T10:00:00.000Z","cli_version":"0.162.0"}}"#,
            #"{"timestamp":"2026-10-08T10:00:06.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"call_u","command":["/bin/zsh","-lc","rm -rf dist"],"cwd":"file:///code/app/web%20site","status":"completed"}}}"#,
        ]
        let r = try #require(CodexSessions.indexed(try thread(lines, id: "uri"), readInFull: true).record)
        #expect(r.commandNotes?.first?.places == [.insideProject])
        #expect(CodexCommands.folder("file:///code/app/web%20site") == "/code/app/web site")
        #expect(CodexCommands.folder("file:///Users/a/%E4%B8%8A") == "/Users/a/上")
        #expect(CodexCommands.folder("file://localhost/code/app") == "/code/app")
        #expect(CodexCommands.folder("/plain/path") == "/plain/path" && CodexCommands.folder("file:///bad%zz") == "/bad%zz")
    }

    /// A command Codex declined did not run: its row says so, whichever call of the kind came last.
    @Test func aDeclinedCommandSaysSo() throws {
        let lines = [
            #"{"timestamp":"2026-10-08T10:00:00.000Z","type":"session_meta","payload":{"id":"dc","cwd":"/code/app","timestamp":"2026-10-08T10:00:00.000Z","cli_version":"0.160.1"}}"#,
            #"{"timestamp":"2026-10-08T10:00:05.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"call_a","command":["/bin/zsh","-lc","rm -rf ~/old"],"cwd":"/code/app","status":"declined"}}}"#,
            #"{"timestamp":"2026-10-08T10:00:06.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"call_b","command":["/bin/zsh","-lc","rm -rf dist"],"cwd":"/code/app","status":"completed"}}}"#,
        ]
        let r = try #require(CodexSessions.indexed(try thread(lines, id: "dc"), readInFull: true).record)
        let row = try #require(RecordCopy.commandRows(r).first)
        #expect(row.count == 2 && row.declined == 1)
        #expect(RecordCopy.commandRow(row).hasSuffix("1 declined, as Codex recorded it"), "\(RecordCopy.commandRow(row))")
        #expect(RecordCopy.commandsNote(.codex).hasPrefix("What Codex asked to run"), "not \"ran\": a declined one did not")
    }

    /// Past the note cap the last note is not the last call: the row says "last listed target".
    @Test func pastTheCapTheRowSaysLastListed() throws {
        var lines: [String] = []
        for i in 0..<CommandNote.limit { lines.append(line(assistant(i % 60, request: "r\(i)", bash: ("t\(i)", "rm -rf build\(i)")))) }
        lines.append(line(assistant(59, request: "rlast", bash: ("tlast", "rm -rf ~/"))))
        let r = try #require(ClaudeTranscripts.parse(SaidFixtures.write(lines, "cap-last.jsonl", in: TestSandbox.tempDirectory("record-cap-last"))))
        let row = try #require(RecordCopy.commandRows(r).first)
        #expect(row.count == CommandNote.limit + 1 && !row.listedAll)
        #expect(RecordCopy.commandRow(row).hasPrefix("Recursive delete · 51 · last listed target inside the project"), "\(RecordCopy.commandRow(row))")
    }

    /// Two deletes named on one line are one record for Show in conversation, which lists each line once.
    @Test func showInConversationNamesEachRecordOnce() throws {
        let lines = [
            #"{"timestamp":"2026-10-08T10:00:00.000Z","type":"session_meta","payload":{"id":"js","cwd":"/code/app","timestamp":"2026-10-08T10:00:00.000Z","cli_version":"0.146.0"}}"#,
            #"{"timestamp":"2026-10-08T10:00:04.000Z","type":"response_item","payload":{"type":"custom_tool_call","name":"exec","call_id":"c2","input":"await tools.exec_command({cmd: \"rm -rf dist\"}); await tools.exec_command({cmd: \"rm -rf build\"});"}}"#,
        ]
        let r = try #require(CodexSessions.indexed(try thread(lines, id: "js"), readInFull: true).record)
        let row = try #require(RecordCopy.commandRows(r).first)
        #expect(row.count == 2 && row.records == [2])
    }

    /// A Codex abort carries no message: the pane says Codex wrote none, not that the record lost one.
    @Test func anAbortWithoutAMessageIsNotSaidToHaveLostOne() throws {
        let lines = [
            #"{"timestamp":"2026-10-08T10:00:00.000Z","type":"session_meta","payload":{"id":"ab","cwd":"/code/app","timestamp":"2026-10-08T10:00:00.000Z","cli_version":"0.160.1"}}"#,
            #"{"timestamp":"2026-10-08T10:05:00.000Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"t2","reason":"replaced","duration_ms":3000}}"#,
        ]
        let r = try #require(CodexSessions.indexed(try thread(lines, id: "ab"), readInFull: true).record)
        let e = try #require(r.endings?.first)
        let focus = RecordFocus(sessionID: r.id, kind: .endings, title: "How turns ended", records: [e.record])
        let words = RecordWords.load(r, positions: [e.record])
        #expect(SessionRecordsPane.sentence(at: e.record, words: words, agent: .codex) == "Codex wrote no words with this record.")
        #expect(!SessionRecordsPane.spoken(session: r, focus: focus, line: e.record, words: words).contains("no longer carries"))
        #expect(SessionRecordsPane.sentence(at: 99, words: words, agent: .codex) == "This record no longer carries a sentence.", "a line not found")
    }

    /// T91: the same command run through `exec_command` and named in an `exec` tool's JavaScript is two notes — one that
    /// ran, one named in the tool input — where the rollout predates `CommandExecution` items.
    @Test func aCommandRunAndTheSameCommandNamedAreTwoNotes() throws {
        let lines = [
            #"{"timestamp":"2026-10-08T10:00:00.000Z","type":"session_meta","payload":{"id":"same","cwd":"/code/app","timestamp":"2026-10-08T10:00:00.000Z","cli_version":"0.146.0"}}"#,
            #"{"timestamp":"2026-10-08T10:00:03.000Z","type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"c1","arguments":"{\"cmd\":\"rm -rf dist\",\"workdir\":\"/code/app\"}"}}"#,
            #"{"timestamp":"2026-10-08T10:00:04.000Z","type":"response_item","payload":{"type":"custom_tool_call","name":"exec","call_id":"c2","input":"await tools.exec_command({cmd: \"rm -rf dist\"});"}}"#,
        ]
        let r = try #require(CodexSessions.indexed(try thread(lines, id: "same"), readInFull: true).record)
        #expect(r.commandCounts == ["recursiveDelete": 2])
        #expect(r.commandNotes?.map(\.named) == [false, true], "one ran, one named in the tool input")
        #expect(r.commandNotes?.allSatisfy { $0.allowedBy == nil } == true, "Codex records no allower")
    }

    /// T91: at most fifty notes a session; the count goes on, and the block says how many it lists.
    @Test func aSessionOverTheNoteCapKeepsItsCount() throws {
        var lines: [String] = []
        for i in 0..<(CommandNote.limit + 10) {
            lines.append(line(assistant(i % 60, request: "r\(i)", bash: ("t\(i)", "rm -rf build\(i)"))))
        }
        let r = try #require(ClaudeTranscripts.parse(SaidFixtures.write(lines, "cap.jsonl", in: TestSandbox.tempDirectory("record-cap"))))
        #expect(r.commandNotes?.count == CommandNote.limit)
        #expect(r.commandCounts == ["recursiveDelete": CommandNote.limit + 10])
        #expect(RecordCopy.commandsCapNote(shown: CommandNote.limit, total: CommandNote.limit + 10) != nil)
        #expect(RecordCopy.commandsCapNote(shown: 3, total: 3) == nil)
    }

    /// T92: a transcript with no `cost-state` has no API time, and one whose API time is zero or has no retry says nothing
    /// about retries — never "Retries 0 s".
    @Test func retriesAreSaidOnlyWhenTheAgentSeparatedSome() throws {
        let plain = try #require(ClaudeTranscripts.parse(SaidFixtures.write([line(assistant(1, request: "r1"))], "nocost.jsonl",
                                                                             in: TestSandbox.tempDirectory("record-nocost"))))
        #expect(plain.apiMs == nil && plain.apiWithoutRetriesMs == nil && plain.compactions == [])
        #expect(LostTimeCopy.retries(apiMs: plain.apiMs, withoutRetriesMs: plain.apiWithoutRetriesMs) == nil)
        #expect(LostTimeCopy.retries(apiMs: 0, withoutRetriesMs: 0) == nil, "zero API time")
        #expect(LostTimeCopy.retries(apiMs: 60_000, withoutRetriesMs: 60_000) == nil, "no retry")
        #expect(LostTimeCopy.retries(apiMs: 60_000, withoutRetriesMs: 59_500) == nil, "under a second")
        #expect(LostTimeCopy.retries(apiMs: .nan, withoutRetriesMs: 1) == nil)
        let manual = [Compaction(trigger: "manual", durationMs: 77_000, preTokens: 120_000, postTokens: 9_000, record: 4),
                      Compaction(trigger: "auto", durationMs: 181_000, preTokens: 170_000, postTokens: 15_000, record: 9)]
        #expect(LostTimeCopy.compactions(manual, agent: .claude) == "compacted 2 times (auto, manual), 77 s, 181 s; kept a median 12.0K of 145K")
        #expect(LostTimeCopy.totalSeconds(manual) == 258)
        #expect(LostTimeCopy.totalSeconds([Compaction(record: 1)]) == nil, "a length not recorded is no total")
        // Past ten minutes a length reads in minutes; a kept size is said only when every compaction recorded one.
        #expect(LostTimeCopy.seconds(599_000) == "599 s" && LostTimeCopy.seconds(700_000) == Format.duration(700))
        let partly = [Compaction(trigger: "auto", durationMs: 95_000, preTokens: 180_000, postTokens: 16_000, record: 1),
                      Compaction(trigger: "auto", durationMs: 90_000, record: 2)]
        #expect(LostTimeCopy.compactions(partly, agent: .claude) == "compacted 2 times (auto), 95 s, 90 s")
    }

    @Test func claudeCodesOwnStatisticsAreReadWithTheirDate() throws {
        let home = TestSandbox.tempDirectory("record-stats")
        try FileManager.default.createDirectory(at: home.appending(path: ".claude"), withIntermediateDirectories: true)
        try #"{"version":5,"lastComputedDate":"2026-09-29","totalSessions":865,"firstSessionDate":"2026-07-28T15:49:24.743Z","dailyActivity":[]}"#
            .write(to: home.appending(path: ".claude/stats-cache.json"), atomically: true, encoding: .utf8)
        let stats = try #require(ClaudeStats.read(home: home))
        #expect(stats.totalSessions == 865 && stats.lastComputed == "2026-09-29")
        #expect(stats.reportLine(indexed: 412, days: 90) == "its own statistics, as of 2026-09-29: 865 sessions since 2026-07-28 · Herdway indexes 412 sessions of the last 90 days")
        #expect(ClaudeStats.read(home: TestSandbox.tempDirectory("record-nostats")) == nil)
    }

    // MARK: The hunt of 2026-10-10, each failing before its fix

    /// A token after `export`, or standing where a subcommand would, never reaches the session cache: only the leading
    /// `VAR=value` words were screened, so `export ANTHROPIC_API_KEY=sk-ant-…` a person approved — or anyone refused — was
    /// kept whole as a prefix, and printed on the inspector's "You allowed most" line.
    @Test func aTokenAfterADeclarationStaysOutOfTheCache() throws {
        let token = "sk-ant-api03-R3v13wS3cr3tR3v13wS3cr3t_0123456789"
        let lines = [
            line(assistant(2, request: "r1", bash: ("t1", "export ANTHROPIC_API_KEY=\(token) && npm test"))),
            line(result(3, id: "t1", decision: ["decision": "accept", "source": "user_temporary"])),
            line(assistant(4, request: "r2", bash: ("t2", "printf \(token) | pbcopy"))),
            line(result(5, id: "t2", decision: ["decision": "reject", "source": "config", "reasonType": "classifier"])),
        ]
        let r = try #require(ClaudeTranscripts.parse(SaidFixtures.write(lines, "export.jsonl", in: TestSandbox.tempDirectory("record-export"))))
        #expect(r.prompts?.approvedPrefixes == ["export": 1, "npm test": 1], "a declaration keeps its bare name")
        #expect(r.prompts?.refusedPrefixes == ["pbcopy": 1], "the part that carries the token has no prefix")
        var index = SessionIndex()
        index.sessions = [r]
        let text = String(decoding: try #require(SessionIndexer.encodeCache(index)), as: UTF8.self)
        #expect(text.range(of: token) == nil, "the cache holds the token")
        #expect(RecordCopy.promptLines(r).allSatisfy { !$0.contains(token) })
    }

    /// An API error ends a turn only when the turn does not go on. Claude Code writes "Connection lost mid-response" and
    /// carries on with the same turn when its next request gets through (9 of 46 such records on one Mac), and each was
    /// counted as a turn that did not finish.
    @Test func anAPIErrorTheTurnCarriedOnPastIsNoEnding() throws {
        func prompt(_ minute: Int, _ text: String = "go on", meta: Bool = false) -> String {
            var r: [String: Any] = ["type": "user", "parentUuid": "p", "uuid": "u\(minute)", "cwd": "/code/app", "sessionId": "s1",
                                    "version": "2.1.294", "timestamp": stamp(minute), "message": ["role": "user", "content": text]]
            if meta { r["isMeta"] = true }
            return line(r)
        }
        func failed(_ minute: Int, _ text: String = "API Error: Connection lost mid-response. The response above may be incomplete.",
                    code: String = "server_error") -> String {
            line(["type": "assistant", "parentUuid": "p", "isApiErrorMessage": true, "error": code, "timestamp": stamp(minute),
                  "message": ["model": "<synthetic>", "stop_reason": "stop_sequence", "usage": usage(0), "content": [["type": "text", "text": text]]]])
        }
        func endings(_ name: String, _ lines: [String]) throws -> [TurnEnding] {
            try #require(ClaudeTranscripts.parse(SaidFixtures.write(lines, name + ".jsonl", in: TestSandbox.tempDirectory("record-" + name)))?.endings)
        }
        // The error, then the same turn's next request, its tool call and its last word.
        let carried = try endings("carried", [prompt(0), line(assistant(1, request: "r1", bash: ("t1", "npm test"))),
                                              line(result(2, id: "t1", decision: nil)), failed(3),
                                              line(assistant(4, request: "r2", bash: ("t2", "npm run lint"))),
                                              line(result(5, id: "t2", decision: nil)), line(assistant(6, request: "r3"))])
        #expect(carried.isEmpty, "the turn went on and finished")
        // A request that fails again is the same ended turn, once, at its last record.
        let twice = try endings("twice", [prompt(0), line(assistant(1, request: "r1")), failed(2), failed(3)])
        #expect(twice.map(\.kind) == [.lostConnection] && twice.first?.record == 4)
        let retried = try endings("retried", [prompt(0), failed(1), line(assistant(2, request: "r1")), failed(3)])
        #expect(retried.map(\.record) == [4], "the first was carried past; the turn ended on the second")
        // What a turn starts from lets the error stand: a prompt, a notification, a message Claude Code marks as its own.
        let stood = try endings("stood", [prompt(0), line(assistant(1, request: "r1")), failed(2), prompt(3), line(assistant(4, request: "r2"))])
        #expect(stood.map(\.kind) == [.lostConnection] && stood.first?.record == 3)
        let notified = try endings("notified", [prompt(0), failed(1), prompt(2, "<task-notification>done</task-notification>"),
                                                line(assistant(3, request: "r1"))])
        #expect(notified.map(\.kind) == [.lostConnection])
        let resumed = try endings("resumed", [prompt(0), failed(1), prompt(2, "Continue from where you left off.", meta: true),
                                              line(assistant(3, request: "r1"))])
        #expect(resumed.map(\.kind) == [.lostConnection])
        // A limit ends its turn whatever follows.
        let limit = try endings("limit-then-reply", [prompt(0), failed(1, "You've hit your session limit · resets 2:20am (America/New_York)", code: "rate_limit"),
                                                     line(assistant(2, request: "r1"))])
        #expect(limit.map(\.kind) == [.limit])
    }

    /// Claude Code's armed continue-at-reset with no limit record before it — the session's sub-agents met the limit and
    /// the model ended its own turn — is that session's limit ending, and its later cancellation lands on it. Dropped, the
    /// session's row showed no ending; after an earlier limit, the notice overwrote that one's own word.
    @Test func anArmedContinueWithNoLimitRecordIsItsOwnEnding() throws {
        func note(_ minute: Int, _ content: String) -> String {
            line(["type": "system", "subtype": "informational", "parentUuid": "p", "timestamp": stamp(minute), "content": content])
        }
        let alone = [line(assistant(1, request: "r1")),
                     note(2, "Usage limit reached · continuing automatically at 2:20am · esc to cancel"),
                     note(14, "Automatic continue cancelled · /rate-limit-options to re-enable")]
        let r = try #require(ClaudeTranscripts.parse(SaidFixtures.write(alone, "armed.jsonl", in: TestSandbox.tempDirectory("record-armed"))))
        let endings = try #require(r.endings)
        #expect(endings.count == 1)
        let e = try #require(endings.first)
        #expect(e.kind == .limit && e.window == .usage && e.record == 2 && e.resetText == "2:20am")
        #expect(e.autoContinue == .cancelled, "the later word is what happened")
        let noted = try #require(ISO8601DateFormatter().date(from: "2026-10-08T14:02:00Z"))
        #expect(e.at == noted)
        #expect(e.resetsAt != nil && e.resetsAt == Calendar.current.nextDate(after: noted, matching: DateComponents(hour: 2, minute: 20), matchingPolicy: .nextTime))
        #expect(RecordCopy.endedCell(r).text == "limit")
        var index = SessionIndex()
        index.sessions = [r]
        #expect(!String(decoding: try #require(SessionIndexer.encodeCache(index)), as: UTF8.self).contains("continuing automatically"))

        // After an earlier window's limit, which Claude Code resumed from, a new armed notice is a new ending.
        let later = [line(["type": "assistant", "parentUuid": "p", "isApiErrorMessage": true, "error": "rate_limit", "timestamp": stamp(1),
                           "quotaLimits": ["status": "rejected", "resetsAt": 1_791_489_600, "rateLimitType": "five_hour"],
                           "message": ["model": "<synthetic>", "usage": usage(0),
                                       "content": [["type": "text", "text": "You've hit your session limit · resets 2:20am (America/New_York)"]]]]),
                     note(2, "Usage limit reached · continuing automatically at 2:20am · esc to cancel"),
                     note(3, "Usage limit reset · continuing automatically"),
                     line(assistant(4, request: "r1")),
                     note(5, "Usage limit reached · continuing automatically at 9am · esc to cancel")]
        let second = try #require(ClaudeTranscripts.parse(SaidFixtures.write(later, "armed2.jsonl", in: TestSandbox.tempDirectory("record-armed2")))?.endings)
        #expect(second.map(\.kind) == [.limit, .limit])
        #expect(second.first?.window == .session && second.first?.autoContinue == .resumed, "the earlier limit keeps its own word")
        #expect(second.last?.window == .usage && second.last?.autoContinue == .armed && second.last?.record == 5 && second.last?.resetText == "9am")
    }
}

/// T90's prefix rule, pinned against the examples read from the Claude Code 2.1.294 binary (docs/RECORD_DELIVERY.md).
@Suite struct PromptPrefixTests {
    @Test func theRuleClaudeCodeSavesForEachExample() {
        let examples: [(String, [String])] = [
            ("npm test", ["npm test"]), ("npm run build", ["npm run"]), ("git commit -m \"x\"", ["git commit"]),
            ("docker compose up -d", ["docker compose up"]), ("kubectl get pods -n x", ["kubectl get pods"]),
            ("make", ["make"]), ("python3 a.py", ["python3"]), ("./gradlew build", ["./gradlew build"]),
            ("NODE_ENV=test npm test", ["NODE_ENV=test npm test"]), ("FOO=1 npm test", ["FOO=1 npm test"]),
            ("sudo npm i", []), ("git status && npm test", ["npm test"]), ("npm ci && npm run build", ["npm ci", "npm run"]),
            ("gcloud compute instances list --format=json", ["gcloud compute instances list"]), ("cd sub && make", ["make"]),
            ("go test ./...", ["go test"]), ("curl https://example.com", ["curl"]),
            // A pipeline is split as Claude Code splits it, and its read-only part asks nothing; a quoted path stops the prefix.
            ("npm test 2>&1 | tail -20", ["npm test"]), ("python3 \"my scripts/a.py\" --fast", ["python3"]),
            // `gcloud compute` and `gcloud beta` take six words; `env` is a wrapper, which gets an exact rule, no prefix.
            ("gcloud compute instances describe my-vm --zone us-east1-b", ["gcloud compute instances describe my-vm"]),
            ("env FOO=1 npm test", []),
        ]
        for (command, rules) in examples { #expect(PromptPrefix.rules(for: command) == rules, "\(command)") }
        #expect(PromptPrefix.rules(for: "a; b; c; d; e; f; g").count == 5, "Claude Code caps one update at five rules")
        #expect(PromptPrefix.rules(for: "ls -la && cat x && git log && make").isEmpty == false)
        #expect(PromptPrefix.rules(for: "ls -la && cat x && git log && make") == ["make"], "read-only parts ask nothing and get no rule")
    }

    /// No word that assigns is part of a prefix, a declaration keeps its bare name, and a word that reads as a key leaves
    /// its part with no prefix (hunt of 2026-10-10): a prefix is the one piece of a command line the index keeps.
    @Test func assignmentsAndTokensStayOutOfAPrefix() {
        let examples: [(String, [String])] = [
            ("export NODE_ENV=production", ["export"]), ("export PATH", ["export"]), ("declare -x FOO=bar", ["declare"]),
            ("typeset x=1", ["typeset"]), ("readonly TOKEN=abc", ["readonly"]), ("local key=value", ["local"]),
            ("make CC=clang all", ["make"]), ("heroku config:set KEY=value", ["heroku config:set"]),
            ("fly secrets set API_KEY=abc", ["fly secrets"]),
            ("printf ghp_" + String(repeating: "a1B", count: 12), []), ("sometool 0123456789abcdef0123456789abcdef", []),
            // Long with no digit is a subcommand, and short with one is a name: both stay.
            ("aws s3api put-bucket-lifecycle-configuration --bucket b", ["aws s3api put-bucket-lifecycle-configuration"]),
            ("kill 1234", ["kill 1234"]),
        ]
        for (command, rules) in examples { #expect(PromptPrefix.rules(for: command) == rules, "\(command)") }
    }
}

/// T90: every `source` and `reasonType` Claude Code 2.1.294 writes is counted once, under one group, and a value this build
/// has not seen keeps its own words; the Prompts block's four states.
@Suite struct PermissionTallyTests {
    @Test func everySourceAndReasonFallsInOneGroup() {
        let written: [(String, String, String?)] = [
            ("accept", "user_temporary", nil), ("accept", "user_permanent", nil), ("reject", "user_reject", nil), ("reject", "user_abort", nil),
            ("accept", "config", "rule"), ("reject", "config", "rule"), ("accept", "config", "mode"),
            ("accept", "config", "classifier"), ("reject", "classifier", nil), ("accept", "hook", nil), ("reject", "config", "hook"),
            ("accept", "config", "safetyCheck"), ("accept", "config", "other"), ("accept", "unknown", nil),
        ]
        var t = PermissionTally()
        for (decision, source, reason) in written { t.add(PermissionSource(decision: decision, source: source, reasonType: reason)) }
        #expect(t.total == written.count)
        #expect(t.allowOnce == 1 && t.allowAlways == 1 && t.deniedByYou == 1 && t.stoppedAtPrompt == 1 && t.answeredByYou == 4)
        #expect(t.byRules == 2 && t.byMode == 1 && t.byAutoMode == 1 && t.refusedByAutoMode == 1 && t.byHook == 2)
        #expect(t.other == 3, "safetyCheck, other and a source this build has not seen")
        #expect(t.answeredByYou + t.byRules + t.byMode + t.byAutoMode + t.refusedByAutoMode + t.byHook + t.other == t.total)
        #expect(PermissionSource(decision: "accept", source: "user_permanent").phrase == "allowed by you (always allow)")
        #expect(PermissionSource(decision: "reject", source: "user_abort").phrase == "stopped by you at the prompt")
        #expect(PermissionSource(decision: "reject", source: "classifier").phrase == "refused by auto mode")
        #expect(PermissionSource(decision: "accept", source: "config", reasonType: "classifier").phrase == "allowed by auto mode")
        #expect(PermissionSource(decision: "reject", source: "config", reasonType: "hook").phrase == "refused by a hook")
        #expect(PermissionSource(decision: "accept", source: "config", reasonType: "safetyCheck").phrase == "allowed (config, safetyCheck)")
    }

    /// At most twenty prefixes a session; one already kept goes on counting.
    @Test func thePrefixListIsCappedAndKeepsCounting() {
        var t = PermissionTally()
        for i in 0..<25 { t.noteApproved("cmd\(i)") }
        #expect(t.approvedPrefixes.count == PermissionTally.prefixLimit)
        t.noteApproved("cmd0")
        #expect(t.approvedPrefixes["cmd0"] == 2)
        #expect(t.approvedPrefixes["cmd24"] == nil)
    }

    /// A person's answer carries no `reasonType` — the binary drops it for every `user_*` source — and survives the cache.
    @Test func aPersonsAnswerHasNoReason() throws {
        let read = try #require(PermissionSource(["decision": "accept", "source": "user_temporary"]))
        #expect(read.reasonType == nil && read.byPerson)
        #expect(PermissionSource(key: read.key) == read)
        #expect(PermissionSource(["decision": "accept", "source": "user_temporary", "reasonType": ""])?.reasonType == nil)
        #expect(PermissionSource(["decision": "accept"]) == nil && PermissionSource(nil) == nil)
    }

    @Test func thePromptsBlockInItsFourStates() {
        var s = ActivityFixtures.record("s", agent: .claude, at: Date(), project: "/code/app")
        s.cliVersion = "2.1.294"
        var t = PermissionTally()
        for _ in 0..<12 { t.add(PermissionSource(decision: "accept", source: "user_temporary")) }
        t.add(PermissionSource(decision: "accept", source: "user_permanent"))
        t.add(PermissionSource(decision: "reject", source: "user_reject"))
        for _ in 0..<31 { t.add(PermissionSource(decision: "accept", source: "config", reasonType: "rule")) }
        for _ in 0..<4 { t.add(PermissionSource(decision: "accept", source: "config", reasonType: "classifier")) }
        t.approvedPrefixes = ["npm test": 9, "git commit": 2, "make": 2, "swift build": 1]
        s.prompts = t
        #expect(RecordCopy.promptLines(s) == ["You answered 14 prompts (12 allow once · 1 always · 1 deny)", "31 under your rules · 4 by auto mode",
                                              "You allowed most: npm test (9) · git commit (2) · make (2)"])
        var old = s
        old.prompts = nil; old.cliVersion = "2.1.280"
        #expect(RecordCopy.promptLines(old) == ["Not recorded by Claude Code 2.1.280; it records who answered each prompt from 2.1.294."])
        var bypassed = old
        bypassed.permissionModes = ["bypassPermissions"]
        #expect(RecordCopy.promptLines(bypassed) == ["No prompts: this session ran with prompts bypassed."])
        var codex = s
        codex.agent = .codex
        #expect(RecordCopy.promptLines(codex) == ["Codex writes no record of approval prompts, so none can be counted here."])
        for line in RecordCopy.promptLines(s) + RecordCopy.promptLines(old) + RecordCopy.promptLines(bypassed) + RecordCopy.promptLines(codex) {
            for banned in ["unsafe", "dangerous", "safe ", "harmless", "will "] { #expect(!line.lowercased().contains(banned), "\(line)") }
        }
    }
}
