import Testing
import Foundation
@testable import Herdway

@Suite(.sandboxedWrites)
struct CodexCompletionAuditTests {
    private let edit = #"{"type":"event_msg","payload":{"type":"item_completed","item":{"id":"edit","type":"FileChange","status":"completed","changes":{"A.swift":{"type":"add","content":"a\nb\n"}}}}}"#
    private let command = #"{"type":"event_msg","payload":{"type":"item_completed","item":{"id":"command","type":"CommandExecution","status":"completed","command":["git","push","--force"],"cwd":"file:///work/app"}}}"#

    private func read(_ lines: [String], bounded: Bool) throws -> SessionRecord {
        let file = TestSandbox.tempDirectory("codex-completions").appending(path: "rollout.jsonl")
        let meta = #"{"type":"session_meta","payload":{"id":"session","cwd":"/work/app"}}"#
        try Data(([meta] + lines).joined(separator: "\n").utf8).write(to: file)
        let thread = CodexSessions.Thread(id: "session", rolloutPath: file.path, createdAt: Date(), updatedAt: Date(),
            cwd: "/work/app", title: "Completion fixture", tokensUsed: 0, model: "gpt-5.5", gitBranch: nil,
            cliVersion: "0.150.0", firstUserMessage: "", archived: false, isSubagent: false, source: "cli")
        let result = CodexSessions.indexed(thread, readInFull: true,
            detailControl: bounded ? .init(length: UInt64(FS.fileSize(file))) : nil)
        #expect(result.detailFailure == nil && !result.readFailed)
        return try #require(result.record)
    }

    @Test func repeatedCompletionsAreCountedOnceInBothReadModes() throws {
        for bounded in [false, true] {
            let record = try read([edit, command, edit, command], bounded: bounded)
            #expect(record.fileEdits?["/work/app/A.swift"]?.creates == 1)
            #expect(record.fileEdits?["/work/app/A.swift"]?.createdLines == 2)
            #expect(record.commandCounts == ["gitPushForce": 1])
            #expect(record.commandNotes?.map(\.record) == [3])
            let details = EditRecords.load(path: "/work/app/A.swift", sessions: [record])
            #expect(!details.unreadable && details.records.count == 1)
            #expect(details.records.first?.line == 2)
        }
    }

    @Test func nestedMCPCompletionsCountOnceWithoutChargingTheirResults() throws {
        let call = #"{"type":"response_item","payload":{"type":"function_call","call_id":"direct","namespace":"mcp__fixture","name":"read","arguments":"{}"}}"#
        let completion = #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"McpToolCall","id":"direct","server":"fixture","tool":"read","status":"completed"}}}"#
        let output = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"direct","output":"visible"}}"#
        let nested = #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"McpToolCall","id":"nested","server":"fixture","tool":"search","status":"completed","result":{"isError":true,"content":[{"type":"text","text":"script-only"}]}}}}"#
        for bounded in [false, true] {
            for direct in [[call, completion], [completion, call]] {
                let record = try read(direct + [output, nested, nested], bounded: bounded)
                #expect(record.toolCalls == ["mcp__fixture__read": 1, "mcp__fixture__search": 1])
                #expect(record.toolErrors == ["mcp__fixture__search": 1])
                #expect(record.toolResultChars == ["mcp__fixture__read": 7])
            }
        }
    }

    @Test func explicitMCPSuccessOverridesErrorWordsInTheReturnedData() throws {
        let call = #"{"type":"response_item","payload":{"type":"function_call","call_id":"c","namespace":"mcp__fixture","name":"read","arguments":"{}"}}"#
        let output = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"c","output":"Timeout settings for the client"}}"#
        let success = #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"McpToolCall","id":"c","server":"fixture","tool":"read","status":"completed","result":{"isError":false}}}}"#
        let failure = success.replacingOccurrences(of: "false", with: "true")
        for bounded in [false, true] {
            for lines in [[call, success, output], [call, output, success]] {
                let record = try read(lines, bounded: bounded)
                #expect(record.toolErrors.isEmpty && record.toolTimeouts.isEmpty)
                #expect(record.toolResultChars == ["mcp__fixture__read": "Timeout settings for the client".count])
            }
            for lines in [[call, output], [call, failure, output], [call, output, failure]] {
                let record = try read(lines, bounded: bounded)
                #expect(record.toolErrors == ["mcp__fixture__read": 1])
                #expect(record.toolTimeouts == ["mcp__fixture__read": 1])
            }
        }
    }

    @Test func outcomeReadersAcceptWhitespaceAndReorderedFields() throws {
        for reordered in [false, true] {
            let lines = try [edit, command].map { text -> String in
                let object = try #require(JSONL.object(Data(text.utf8)))
                if reordered {
                    // Sorted JSON places payload before type; the command/patch can push type beyond a fixed prefix.
                    return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
                }
                return text.replacingOccurrences(of: "\":", with: "\": ")
            }
            #expect(CodexEdits.changes(line: Data(lines[0].utf8), cwd: "/work/app")?.count == 1)
            #expect(CodexCommands.executed(line: Data(lines[1].utf8))?.command.text == "git push --force")
            for bounded in [false, true] {
                let record = try read(lines, bounded: bounded)
                #expect(record.fileEdits?["/work/app/A.swift"]?.creates == 1)
                #expect(record.commandCounts == ["gitPushForce": 1])
                #expect(EditRecords.load(path: "/work/app/A.swift", sessions: [record]).records.count == 1)
            }
        }
    }

    @Test func largeOutputAndNestedCommandFieldsCannotHideOrReplaceTheExecutedCommand() throws {
        let item: [String: Any] = ["type": "CommandExecution", "id": "execution", "status": "completed",
            "annotation": ["command": ["rm", "-rf", "unrelated"], "cwd": "/wrong", "status": "declined"],
            "command": ["git", "push", "--force"], "cwd": "file:///work/app",
            "aggregated_output": String(repeating: "output ", count: 10_000)]
        let object: [String: Any] = ["type": "event_msg", "payload": ["type": "item_completed", "item": item]]
        let line = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let executed = try #require(CodexCommands.executed(line: line))
        #expect(executed.command.text == "git push --force")
        #expect(executed.command.workdir == "/work/app" && executed.status == .completed)
        for bounded in [false, true] {
            let record = try read([String(decoding: line, as: UTF8.self)], bounded: bounded)
            #expect(record.commandCounts == ["gitPushForce": 1])
        }
    }

    @Test func endingsAndCompactionsUseTheEnvelopeRegardlessOfFieldOrder() throws {
        let padding = String(repeating: "x", count: 500)
        let ending = #"{"padding":"\#(padding)","payload":{"type":"turn_aborted","reason":"interrupted"},"type":"event_msg"}"#
        let compaction = #"{"padding":"\#(padding)","payload":{},"type":"compacted"}"#
        for bounded in [false, true] {
            let record = try read([ending, compaction], bounded: bounded)
            #expect(record.endings?.map(\.kind) == [.stoppedByYou])
            #expect(record.compactions?.count == 1)
        }
    }

    @Test func nestedExamplesAreNotRecordedAsCompletedOperations() throws {
        for line in [edit, command] {
            let embedded = #"{"type":"event_msg","payload":{"type":"warning","example":\#(line)}}"#
            #expect(CodexEdits.changes(line: Data(embedded.utf8), cwd: "/work/app") == nil)
            #expect(CodexCommands.executed(line: Data(embedded.utf8)) == nil)
            for bounded in [false, true] {
                let record = try read([embedded], bounded: bounded)
                #expect(record.fileEdits?.isEmpty == true)
                #expect(record.commandCounts?.isEmpty == true)
            }
        }
    }
}

@Suite(.sandboxedWrites)
struct SessionAuditFollowupOctoberTests {
    @Test func projectsKnownOnlyThroughCommandsOrHooksAreListed() throws {
        let commandProject = TestSandbox.tempDirectory("command-only-project").path
        let hookProject = TestSandbox.tempDirectory("hook-only-project").path
        var inventory = Inventory()
        inventory.commands = [CommandRecord(agent: .claude, scope: .project, projectPath: commandProject, pluginId: nil,
                                            kind: .claudeCommand, name: "review", description: "", argumentHint: nil,
                                            path: commandProject + "/.claude/commands/review.md", bytes: 0,
                                            tokensEstimate: 0, modified: nil, usageCount: 0)]
        inventory.hooks = [HookRecord(agent: .claude, scope: .project, projectPath: hookProject, pluginId: nil,
                                     sourceFile: hookProject + "/.claude/settings.json", index: 0, event: "PreToolUse",
                                     matcher: "*", type: .command, command: "echo check", timeoutSeconds: nil,
                                     isAsync: false, scriptPath: nil, scriptExists: nil, scriptExecutable: nil,
                                     interpreter: nil, estimatedStartupMs: 0, firesOnEveryTool: true, enabled: true,
                                     issues: [], security: SecuritySummary())]
        let projects = ProjectAssembler.assemble(inventory: inventory, sessions: SessionIndex(), includeTemporary: true)
        let command = try #require(projects.first { $0.path == ProjectAssembler.normalize(commandProject) })
        let hook = try #require(projects.first { $0.path == ProjectAssembler.normalize(hookProject) })
        #expect(command.localCommandCount == 1 && command.localHookCount == 0)
        #expect(hook.localHookCount == 1 && hook.localCommandCount == 0)
    }

    private func fork() throws -> (record: SessionRecord, transcript: URL, sidecar: URL) {
        let directory = TestSandbox.tempDirectory("fork-timeline").appending(path: "project/session/subagents")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func assistant(_ request: String, input: Int, tool: String? = nil) -> String {
            let content = tool.map { #"[{"type":"tool_use","id":"\#($0)","name":"Agent","input":{}}]"# }
                ?? #"[{"type":"text","text":"Done"}]"#
            return #"{"type":"assistant","sessionId":"session","cwd":"/project","timestamp":"2026-10-07T10:00:00.000Z","requestId":"\#(request)","message":{"id":"m-\#(request)","model":"claude-opus-5","stop_reason":"end_turn","usage":{"input_tokens":\#(input),"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":10},"content":\#(content)}}"#
        }
        let transcript = directory.appending(path: "agent-child.jsonl")
        let sidecar = directory.appending(path: "agent-child.meta.json")
        try [assistant("copied-1", input: 50_000), assistant("copied-spawn", input: 60_000, tool: "spawn"),
             assistant("own", input: 100)].joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)
        try #"{"agentType":"fork","isFork":true,"toolUseId":"spawn","parentAgentId":"spawner","spawnDepth":2}"#
            .write(to: sidecar, atomically: true, encoding: .utf8)
        let record = try #require(ClaudeTranscripts.parse(transcript, child: .init(parentSessionId: "session", workflowRunId: nil)))
        #expect(record.parentSessionId == "session:agent-spawner")
        #expect(record.turns == 1)
        return (record, transcript, sidecar)
    }

    @Test func aForkTimelineContainsOnlyTheChildsOwnRequests() throws {
        let fixture = try fork()
        let timeline = RequestTimeline.build(for: fixture.record, calibration: ToolTokenCalibration())
        #expect(timeline.points.map(\.requestKey) == ["own"])
        #expect(timeline.points.map(\.context) == [100])
        #expect(timeline.points.map(\.outputTokens) == [10])
        #expect(timeline.isComplete)
    }

    @Test func changingAForksSidecarInvalidatesItsDiskAndMemoryTimeline() throws {
        let fixture = try fork()
        let calibration = ToolTokenCalibration()
        let first = RequestTimeline.build(for: fixture.record, calibration: calibration)
        let key = try #require(TimelineCache.key(for: fixture.record, calibration: calibration))
        let stamp = try #require(TimelineCache.stamp(of: fixture.transcript))
        let disk = TimelineCache(directory: TestSandbox.tempDirectory("fork-timeline-cache"))
        #expect(disk.write(first, key: key))
        #expect(disk.read(key) == .hit(first))

        // Only the sidecar changes: an id the transcript does not hold means no request is copied.
        try #"{"agentType":"fork","isFork":true,"toolUseId":"unknown"}"#
            .write(to: fixture.sidecar, atomically: true, encoding: .utf8)
        let changed = try #require(TimelineCache.key(for: fixture.record, calibration: calibration))
        #expect(TimelineCache.stamp(of: fixture.transcript) == stamp)
        #expect(changed != key)
        #expect(disk.read(changed) == .changed)
        let resolution = TimelineStore.resolve(fixture.record, calibration: calibration, previous: (key, first), disk: disk)
        #expect(resolution.source == .built)
        #expect(resolution.timeline.points.map(\.requestKey) == ["copied-1", "copied-spawn", "own"])
        #expect(resolution.key == changed)
        #expect(TimelineCache.keyToStore(first, before: key, after: stamp, metadataAfter: changed.metadata) == nil,
                "a sidecar that moved during a walk must not leave a reusable entry")

        try FileManager.default.removeItem(at: fixture.sidecar)
        let missing = try #require(TimelineCache.key(for: fixture.record, calibration: calibration))
        #expect(missing != changed && missing != key)
        #expect(disk.read(missing) == .changed)
    }
}
