import Foundation
import MemoPierKit

/// The step positions stored in Herdway are one-based. Antigravity's SQLite and JSONL both use zero-based step indices.
enum AntigravityDiagnostics {
    static func arguments(_ call: ProtoMessage?) -> [String: Any] {
        guard let text = call?.string(AntigravityProto.toolArguments), text.utf8.count <= 1_000_000 else { return [:] }
        return JSONL.object(Data(text.utf8)) ?? [:]
    }

    /// The inspector asks only for recall calls that were identified when the record was indexed.
    static func recallQueries(for record: SessionRecord) -> [String: String] {
        guard record.transcriptPath.hasSuffix(".db") else { return [:] }
        let indices = (record.memoryCalls ?? []).compactMap { call -> Int? in
            guard call.tool == "recall", call.id.hasPrefix("step-"),
                  let position = Int(call.id.dropFirst(5)), position > 0 else { return nil }
            return position - 1
        }
        guard !indices.isEmpty, !Task.isCancelled else { return [:] }
        let selected = indices.prefix(50).map(String.init).joined(separator: ",")
        let rows = SQLite.projected(path: record.transcriptPath, sql: """
            SELECT idx, CASE WHEN length(metadata) <= 1000000 THEN metadata END AS metadata,
                   CASE WHEN step_type = 38 AND length(step_payload) <= 524288 THEN step_payload END AS native_payload
            FROM steps WHERE idx IN (\(selected))
            """, patience: .once) { row in
            guard !Task.isCancelled, let index = row["idx"] as? Int else { return [:] }
            if let data = row["native_payload"] as? Data, let mcp = ProtoMessage(data)?.message(47) {
                guard mcp.string(1) == "memopier", let invocation = mcp.message(2), invocation.string(2) == "recall" else { return [:] }
                if let query = arguments(invocation).string("query") {
                    return ["id": "step-\(index + 1)", "query": String(query.prefix(4096))]
                }
            }
            guard let metadata = row["metadata"] as? Data, let call = ProtoMessage(metadata)?.message(AntigravityProto.stepToolCall),
                  let name = call.string(2) else { return [:] }
            let args = arguments(call)
            let key = toolKey(name, arguments: args)
            guard ["mcp__memopier__recall", "mcp_memopier_recall"].contains(key) else { return [:] }
            let input = name == "call_mcp_tool" ? args["Arguments"] as? [String: Any] : args
            guard let query = input?.string("query") else { return [:] }
            return ["id": "step-\(index + 1)", "query": String(query.prefix(4096))]
        }
        var queries: [String: String] = [:]
        for row in (try? rows.get()) ?? [] {
            if let id = row["id"] as? String, let query = row["query"] as? String { queries[id] = query }
        }
        return queries
    }

    /// The generic dispatcher names the attempted server and tool in its call arguments, including on failures.
    static func toolKey(_ name: String, arguments: @autoclosure () -> [String: Any]) -> String {
        guard name == "call_mcp_tool" else { return name }
        let args = arguments()
        guard let server = args.string("ServerName")?.nonEmpty, let tool = args.string("ToolName")?.nonEmpty,
              server.utf8.count <= 256, tool.utf8.count <= 256 else { return name }
        return "mcp__\(server)__\(tool)"
    }

    /// Only the host's leading timestamp lines are a wrapper. Never search for a report header
    /// inside quoted tool output: AgentSurface must still see and validate the entire result.
    static func mcpDisplayResult(_ text: String) -> String {
        var result = text[...]
        for prefix in ["Created At: ", "Completed At: "] {
            guard result.hasPrefix(prefix), let newline = result.firstIndex(of: "\n"),
                  ClaudeTranscripts.date(String(result[result.startIndex..<newline].dropFirst(prefix.count))) != nil else { break }
            result = result[result.index(after: newline)...]
        }
        return String(result)
    }

    /// What agy writes before a finished command's status, in a generic step's result.
    static let exitPhrase = "Command exited with code "

    /// The exit status at the start of `CortexStepGeneric.result`'s text: `exitPhrase`, an optional leading `-`,
    /// and ASCII digits; nil otherwise. Reading the structured field prefix avoids false matches in `CommandLine`.
    static func exitCode(inGenericPayload data: Data?) -> Int? {
        guard let data, let text = ProtoMessage.genericResultPrefix(data), text.hasPrefix(exitPhrase) else { return nil }
        let rest = text.dropFirst(exitPhrase.count)
        let sign = rest.first == "-" ? "-" : ""
        let digits = rest.dropFirst(sign.count).prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return Int(sign + digits)
    }

    static func spokenText(_ payload: ProtoMessage?, user: Bool) -> String? {
        if user {
            return AntigravityProto.typedInput(payload?.message(AntigravityProto.userInput)).map(AntigravityConversations.typedText)?.nonEmpty
        }
        let planner = payload?.message(20)
        return planner?.string(8)?.nonEmpty ?? planner?.string(1)?.nonEmpty
    }

    static func lastWords(_ path: String, limit: Int) -> LastWords {
        var words = LastWords()
        var logOutcome: RecapReader.ReadOutcome?
        if let log = AntigravityConversations.transcript(forConversation: path) {
            var promptIndex = -1, replyIndex = -1
            let outcome = RecapReader.readBackward(at: log, byteLimit: limit) { line in
                guard let object = JSONL.object(line), let index = object["step_index"] as? Int,
                      let segment = TranscriptSearch.antigravitySegments(object, includeTools: false).first else { return true }
                let said = LastWords.Said(text: segment.text, at: ClaudeTranscripts.date(segment.stamp))
                if segment.speaker == .you && index > promptIndex { words.prompt = said; promptIndex = index }
                if segment.speaker == .agent && index > replyIndex { words.reply = said; replyIndex = index }
                return true
            }
            logOutcome = outcome
            if outcome == .cancelled { return LastWords(unreadable: true) }
            if outcome == .byteLimit || outcome == .readFailed {
                words.promptNotRead = words.prompt == nil; words.replyNotRead = words.reply == nil
            }
            if words.prompt != nil && words.reply != nil { return words }
        }
        guard path.hasSuffix(".db") else {
            if words.prompt == nil && words.reply == nil {
                words.unreadable = logOutcome == nil || logOutcome == .readFailed
            }
            return words
        }
        var dbFailed = false
        for user in [true, false] where (user ? words.prompt : words.reply) == nil {
            // A planner can call tools repeatedly between two spoken replies. Bound the number and size of payloads read.
            let type = user ? AntigravityProto.userInputStep : AntigravityProto.plannerResponseStep
            let sql = "SELECT CASE WHEN length(step_payload) <= 524288 THEN step_payload END AS body, metadata FROM steps WHERE step_type = \(type) ORDER BY idx DESC LIMIT 12"
            switch SQLite.read(path: path, sql: sql, patience: .once) {
            case .success(let rows):
                var found: LastWords.Said?
                var blockedByOversized = false
                for row in rows {
                    guard let body = row["body"] as? Data else {
                        // A step whose payload exceeded the 512 KB cap was skipped by SQL: do not fall through past
                        // it and silently return an older prompt or reply as if it were the newest one.
                        blockedByOversized = true
                        break
                    }
                    guard let text = spokenText(ProtoMessage(body), user: user) else { continue }
                    found = LastWords.Said(text: text, at: (row["metadata"] as? Data).flatMap(ProtoMessage.init)?.timestamp(1))
                    break
                }
                let incomplete = found == nil && (blockedByOversized || rows.count == 12)
                if user { words.prompt = found; words.promptNotRead = incomplete }
                else { words.reply = found; words.replyNotRead = incomplete }
            case .failure:
                dbFailed = true
                if user { words.promptNotRead = true } else { words.replyNotRead = true }
            }
        }
        if dbFailed && words.prompt == nil && words.reply == nil {
            words.unreadable = true
        }
        return words
    }

    /// How long until a limit resets, as agy says it: "Individual quota reached. … Resets in 4h34m12s." for the 5-hour
    /// quota, "Quota pool exhausted. … Resets in 163h20m5s." for the weekly pool. Without it every Antigravity limit
    /// read "usage limit" with no reset, never met its quota card, and the two windows merged into one event a day.
    static func resetsIn(_ message: String) -> TimeInterval? {
        // Match Go `time.Duration` and spaced forms (`4h34m12s`, `163h20m5s`, `2d 3h`, `1.5s`) while rejecting
        // sub-second units such as `500ms` (whose `m` otherwise matched as 500 minutes).
        guard let match = message.firstMatch(of: /[Rr]esets in\s+(?:(\d+)d\s*)?(?:(\d+)h\s*)?(?:(\d+)m(?!s)\s*)?(?:(\d+(?:\.\d+)?)s\b)?/) else { return nil }
        let seconds = [(match.1, 86_400.0), (match.2, 3_600.0), (match.3, 60.0), (match.4, 1.0)].reduce(0.0) { total, part in
            total + (part.0.flatMap { Double($0) } ?? 0) * part.1
        }
        return seconds > 0 ? seconds : nil
    }

    static func errorKind(_ message: String) -> TurnEnding.Kind {
        let value = message.lowercased()
        if ["cancelled by the user", "canceled by the user", "cancelled by user", "canceled by user", "user requested cancellation"].contains(where: value.contains) { return .stoppedByYou }
        if ["quota", "rate limit", "rate_limit", "resource_exhausted", "resource exhausted", "too many requests"].contains(where: value.contains) { return .limit }
        if ["overloaded", "at capacity", "high demand"].contains(where: value.contains) { return .overloaded }
        if ["connection reset", "connection lost", "stream interrupted"].contains(where: value.contains) { return .lostConnection }
        if ["connection refused", "could not connect", "deadline exceeded", "timed out"].contains(where: value.contains) { return .couldNotConnect }
        return .error
    }

    /// Decode only the bounded payloads needed for diagnostics. Tool arguments, responses and prompt text stay out of the index.
    static func apply(_ steps: [[String: Any]], facts: AntigravityEdits.StepFacts, record: inout SessionRecord, summary: AntigravitySummary?, home: String) {
        var commands = RecordedOutcomes.CommandLog()
        var executions = SessionRecord.CommandExecutions()
        var terminal: TurnEnding?
        var earlier: [TurnEnding] = []
        var memory = MemoryActivityReader()
        for row in steps {
            guard let index = row["idx"] as? Int, (0..<Int.max).contains(index),
                  let type = row["step_type"] as? Int else { continue }
            let position = index + 1
            let status = facts.status[index]
            let meta = (row["metadata"] as? Data).flatMap(ProtoMessage.init)
            let at = meta?.timestamp(8) ?? meta?.timestamp(1)
            let call = meta?.message(AntigravityProto.stepToolCall)
            let name = call?.string(2)
            let body = (row["diagnostic_payload"] as? Data).flatMap(ProtoMessage.init)
            let error = (row["step_error"] as? Data).flatMap(ProtoMessage.init) ?? body?.message(24)?.message(3)
            let message = error?.string(1)?.nonEmpty ?? error?.string(2) ?? ""
            if type == 14 {
                if let terminal, terminal.kind != .finished { earlier.append(terminal) }
                record.lastPromptAt = at
                terminal = nil
            }
            if type == 15 { record.lastReplyLine = position }
            if let name, type != 15 && type != 14 {
                let failed = status == AntigravityProto.stepError
                if failed {
                    let key = toolKey(name, arguments: arguments(call))
                    record.toolErrors[key, default: 0] += 1
                    if ["timeout", "timed out", "deadline exceeded"].contains(where: message.lowercased().contains) {
                        record.toolTimeouts[key, default: 0] += 1
                    }
                }
                if name == "run_command", status == AntigravityProto.stepDone || failed {
                    let args = arguments(call)
                    let result = body?.message(28)
                    if result?.int(14) != 1 {
                        executions.run += 1
                        // agy 1.5 runs a command as a generic step (132), whose result says "Command exited with code 1"
                        // (field 140.2.1) and has no field 28. Read structurally from field 140.2.1 so a command line
                        // mentioning that phrase in field 140.1 cannot override the real exit status.
                        let exit = result.map { $0.int(6) } ?? Self.exitCode(inGenericPayload: row["command_payload"] as? Data)
                        if failed || (exit ?? 0) != 0 { executions.failed += 1 }
                        if let command = args.string("CommandLine") ?? result?.string(23) {
                            RecordedOutcomes.log(command, into: &commands, toolUse: nil, cwd: args.string("Cwd") ?? record.projectPath,
                                project: record.projectPath.nonEmpty, home: home, at: at, line: position)
                        }
                    }
                }
                if name == "invoke_subagent", status == AntigravityProto.stepDone {
                    let args = arguments(call)
                    let names = (args["Subagents"] as? [[String: Any]] ?? []).compactMap { $0.string("AgentName") ?? $0.string("Agent") }
                    // agy 1.5 names one spawn by its type: `{Prompt, Role, TypeName}`.
                    for child in names.isEmpty ? [args.string("SubagentName") ?? args.string("TypeName")?.nonEmpty ?? "Subagent"] : names {
                        record.agentsSpawned[String(child.prefix(100)), default: 0] += 1
                    }
                }
            }
            if type == 38, let mcp = body?.message(47), mcp.string(1) == "memopier", let invocation = mcp.message(2), let tool = invocation.string(2) {
                memory.antigravityCall(tool: tool, id: "step-\(position)", at: at, result: mcp.string(3) ?? "", failed: status == 7)
            } else if name == "call_mcp_tool", type != 15, type != 14 {
                let args = arguments(call)
                let refs = (args["Arguments"] as? [String: Any])?["refs"] as? [String] ?? []
                let result = body?.message(140)?.message(2)
                if let envelope = result?.message(6) {
                    // A present Any is authoritative; never reinterpret a foreign or malformed payload
                    // using its display text, which may contain a quoted MemoPier report.
                    if envelope.string(1) == "type.googleapis.com/exa.cortex.core.tools.McpTool",
                       let mcp = envelope.message(2), mcp.string(1) == "memopier",
                       let tool = mcp.message(2)?.string(2) {
                        memory.antigravityCall(tool: tool, id: "step-\(position)", at: at,
                            result: mcp.string(3) ?? "", failed: status == 7, refs: refs)
                    }
                } else if args.string("ServerName") == "memopier", let tool = args.string("ToolName") {
                    memory.antigravityCall(tool: tool, id: "step-\(position)", at: at,
                        result: mcpDisplayResult(result?.string(1) ?? ""), failed: status == 7, refs: refs)
                }
            } else if let name, type != 15, name.hasPrefix("mcp__memopier__") || name.hasPrefix("mcp_memopier_") {
                memory.antigravityCall(tool: name, id: "step-\(position)", at: at,
                    result: body?.message(140)?.message(2)?.string(1) ?? "", failed: status == 7)
            }
            if type == 101, let text = body?.message(114)?.string(1) { memory.antigravityStartup(text) }
            // A later planner step supersedes a failed tool. An idle session can end at the
            // host's explicit permission refusal without writing a planner error.
            if type == 15 || type == 17 {
                terminal = nil
                let kind: TurnEnding.Kind?
                if status == 7 || type == 17 { kind = errorKind(message) }
                else if status == 6 || status == 12 { kind = .aborted }
                else if status == 3, let planner = body?.message(20), planner.messages(7).isEmpty,
                        spokenText(body, user: false) != nil { kind = .finished }
                else { kind = nil }
                if let kind {
                    var ending = TurnEnding(kind: kind, window: kind == .limit ? .usage : nil,
                        message: kind == .error ? String(message.prefix(TurnEnding.messageLimit)).nonEmpty : nil,
                        at: at, record: position, turnStartedAt: record.lastPromptAt)
                    if kind == .limit, let at, let wait = Self.resetsIn(message) {
                        ending.resetsAt = at.addingTimeInterval(wait)
                        ending.window = wait <= 6 * 3600 ? .session : .weekly
                    }
                    terminal = ending
                }
            } else if type == 132, status == AntigravityProto.stepError, summary?.status == "CASCADE_RUN_STATUS_IDLE",
                      message.hasPrefix("permission check failed for "), message.contains(": user denied permission for ") {
                terminal = TurnEnding(kind: .error, message: "user denied permission", at: at,
                                      record: position, turnStartedAt: record.lastPromptAt)
            } else if type != 23 && type != 101 { terminal = nil }
        }
        record.commandNotes = commands.notes
        record.commandCounts = commands.counts
        record.commandExecutions = executions
        if summary?.status != "CASCADE_RUN_STATUS_RUNNING", summary?.notFullyIdle != true, let terminal {
            if terminal.kind == .finished { record.finishedEnding = terminal }
            else { earlier.append(terminal) }
        }
        record.endings = earlier
        memory.apply(to: &record, full: true, fallbackHost: record.source)
    }

    static func recordWords(_ session: SessionRecord, positions: Set<Int>) -> RecordWords {
        var out = RecordWords()
        let indices = positions.filter { $0 > 0 }.sorted().map { String($0 - 1) }.joined(separator: ",")
        guard !indices.isEmpty else { return out }
        let queries = [
            "SELECT idx, metadata, substr(error_details, 1, 65536) AS error_details, CASE WHEN length(step_payload) <= 524288 THEN step_payload END AS step_payload FROM steps WHERE idx IN (\(indices))",
            "SELECT idx, metadata, CASE WHEN length(step_payload) <= 524288 THEN step_payload END AS step_payload FROM steps WHERE idx IN (\(indices))",
            "SELECT idx, metadata, substr(error_details, 1, 65536) AS error_details FROM steps WHERE idx IN (\(indices))",
            "SELECT idx, metadata FROM steps WHERE idx IN (\(indices))",
        ]
        var rows: Result<[[String: Any]], SQLite.ReadFailure> = .success([])
        for sql in queries {
            rows = SQLite.read(path: session.transcriptPath, sql: sql)
            if case .failure(let reason) = rows, reason.isSchemaAnswer { continue }
            break
        }
        guard case .success(let fetched) = rows else {
            out.unreadable = true
            return out
        }
        for row in fetched {
            guard let idx = row["idx"] as? Int else { continue }
            let line = idx + 1
            let meta = (row["metadata"] as? Data).flatMap(ProtoMessage.init)
            let body = (row["step_payload"] as? Data).flatMap(ProtoMessage.init)
            out.times[line] = meta?.timestamp(8) ?? meta?.timestamp(1)
            let call = meta?.message(AntigravityProto.stepToolCall)
            if call?.string(2) == "run_command" {
                let args = arguments(call)
                let command = args.string("CommandLine") ?? body?.message(28)?.string(23)
                out.commands[line] = command.map { [$0] }
                out.cwds[line] = args.string("Cwd")
            }
            if let error = (row["error_details"] as? Data).flatMap(ProtoMessage.init) ?? body?.message(24)?.message(3) {
                out.sentences[line] = error.string(1)?.nonEmpty ?? error.string(2)?.nonEmpty
            }
            out.read.insert(line)
        }
        out.unreadable = !positions.isSubset(of: out.read)
        return out
    }

    static func timeline(_ url: URL, record: SessionRecord) -> SessionTimeline {
        var timeline = SessionTimeline(recordID: record.id, agent: .antigravity, contextWindow: record.contextWindow, hasParts: false)
        guard url.pathExtension == "db" else {
            timeline.isComplete = false; timeline.truncationReason = "this conversation has no readable request database"
            return timeline
        }
        guard case .success(let rows) = AntigravityRequest.read(url.path, patience: .once),
              case .success(let markers) = SQLite.read(path: url.path, sql: "SELECT idx, step_payload FROM steps WHERE step_type = 23 AND length(step_payload) <= 1048576", patience: .once) else {
            timeline.readStoppedEarly = true; timeline.isComplete = false
            timeline.truncationReason = "the conversation database could not be read"
            return timeline
        }
        let checkpoints = markers.compactMap { row -> Int? in
            guard let bytes = row["step_payload"] as? Data, let cp = ProtoMessage(bytes)?.message(30),
                  cp.int(9) == 0, cp.string(5)?.nonEmpty != nil || cp.varint(12) != nil else { return nil }
            return row["idx"] as? Int
        }.sorted()
        var priorStep: Int?
        var marker = 0
        for row in rows {
            guard let reading = row["request"] as? AntigravityRequest,
                  let usage = reading.usage, let tokens = reading.context else { continue }
            let index = timeline.points.count + 1
            let step = reading.steps.min().map { Int(clamping: $0) }
            var compacted = false
            if let step {
                while marker < checkpoints.count && checkpoints[marker] < step {
                    if let priorStep, checkpoints[marker] > priorStep { compacted = true }
                    marker += 1
                }
                priorStep = step
            }
            if compacted, let from = timeline.points.last?.context {
                timeline.gaps.append(.init(beforeIndex: index, cause: .compaction(trigger: "checkpoint", preTokens: from, postTokens: tokens,
                    droppedTokens: max(0, from - tokens)), from: from, to: tokens))
            }
            timeline.points.append(.init(index: index, requestKey: "request \(row["idx"] as? Int ?? index)", context: tokens,
                outputTokens: usage.output, thinkingTokens: reading.thinking,
                model: reading.model, parts: [.init(kind: .baseline, tokens: tokens)],
                isBaseline: index == 1 || compacted))
        }
        return timeline
    }
}
