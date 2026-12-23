import Foundation
import MemoPierKit
import Testing
@testable import Herdway

@Suite(.sandboxedWrites, .serialized)
struct MemoryActivityTests {
    func session(_ id: String = "fixture", agent: AgentKind = .codex, at: Date = Date(timeIntervalSince1970: 100)) -> SessionRecord {
        SessionRecord(agent: agent, sessionId: id, projectPath: "/fixture", title: "Fixture", firstPrompt: "",
            startedAt: at, endedAt: nil, models: [], usage: TokenUsage(), costEstimate: nil, turns: 0, userMessages: 0,
            toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
            firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil, transcriptPath: "", transcriptBytes: 0,
            cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
    }
    @Test func hostSurfacesAreExactAndUnknownStaysUnknown() throws {
        for (raw, agent, expected) in [
            ("codex-tui", AgentKind.codex, MemoryHostSurface.codexTerminal), ("Codex Desktop", .codex, .codexDesktop),
            ("codex_work_desktop", .codex, .codexDesktop), ("codex_exec", .codex, .codexExec), ("cli", .claude, .claudeTerminal), ("claude-desktop", .claude, .claudeDesktop),
            ("sdk-cli", .claude, .claudeNonInteractive), ("future-host", .codex, .unknown)] {
            #expect(MemoryHostSurface.parse(raw, agent: agent) == expected)
        }
        #expect(MemoryHostSurface.parse("vscode", agent: .codex) == .unknown)
    }
    func codex(_ id: String, tool: String = "recall", text: String, extra: [String: Any] = [:]) -> [String: Any] {
        var item: [String: Any] = ["type": "McpToolCall", "id": id, "server": "memopier", "tool": tool,
            "status": "completed", "arguments": ["query": "PRIVATE QUERY", "refs": ["mem_aabbccdd@2"]],
            "result": ["content": [["type": "text", "text": text]]]]
        item.merge(extra) { _, new in new }
        return ["type": "event_msg", "timestamp": "1970-01-01T00:01:40Z", "payload": ["type": "item_completed", "item": item]]
    }
    @Test func codexOutcomesCapAndExpandLinks() throws {
        var reader = MemoryActivityReader()
        let clear = "1 project memory for \"q\":\n- mem_aabbccdd@2 · fact · codex · 2026-11-10\n  PRIVATE MEMORY\nVerify before relying on these; expand(refs) shows details and evidence."
        let weak = "No project memory clearly matches \"q\".\nWeak match (shares few words with the query; probably unrelated):\n- mem_aabbccdd@2 · fact · codex · 2026-11-10\n  PRIVATE MEMORY\nIf you establish the answer, remember it for the next agent."
        let none = "No project memory matches \"q\".\nIf you establish the answer, remember it for the next agent."
        for (id, text, expected) in [("clear", clear, "strong"), ("weak", weak, "weakOnly"), ("none", none, "none"), ("old", "No project memory matches q.", "unknown")] {
            reader.consume(codex(id, text: text), agent: .codex)
            #expect(reader.calls.last?.outcome == expected)
        }
        reader.consume(codex("expand", tool: "expand", text: "mem_aabbccdd@2"), agent: .codex)
        for i in 5..<60 { reader.consume(codex("call-\(i)", text: none), agent: .codex) }
        var record = session()
        reader.apply(to: &record, full: true)
        #expect(record.memoryCalls?.count == 50)
        #expect(record.memoryCallsBeyondCap == 10)
        #expect(record.memoryCalls?.first?.expandedLater == true)
        #expect(reader.queries.isEmpty)
        let cache = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        #expect(!cache.contains("PRIVATE QUERY")); #expect(!cache.contains("PRIVATE MEMORY"))
    }
    @Test func claudeStreamingCallsDeduplicateAndParallelLabelsDiffer() throws {
        var reader = MemoryActivityReader()
        let object: [String: Any] = ["type": "assistant", "entrypoint": "cli", "timestamp": "1970-01-01T00:01:40Z", "message": ["content": [
            ["type": "tool_use", "name": "mcp__memopier__recall", "id": "first", "input": ["query": "PRIVATE QUERY"]],
            ["type": "tool_use", "name": "mcp__memopier__recall", "id": "second", "input": ["query": "OTHER QUERY"]]]]]
        reader.consume(object, agent: .claude); reader.consume(object, agent: .claude)
        reader.consume(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "first", "content": "No project memory matches \"q\".\nIf you establish the answer, remember it for the next agent."]]]], agent: .claude)
        #expect(reader.calls.count == 2)
        #expect(reader.calls[0].outcome == "none")
        #expect(MemoryLabels.key(session(agent: .claude), reader.calls[0]) != MemoryLabels.key(session(agent: .claude), reader.calls[1]))
        reader.consume(["type": "attachment", "attachment": ["type": "mcp_instructions_delta", "addedNames": ["memopier"]]], agent: .claude)
        #expect(reader.delivery.toolsListed == true); #expect(reader.delivery.startupText == true)
    }
    @Test func failedAndUnreadExpansionsDoNotCountAsReadingRecallResults() throws {
        let clear = "1 project memory for \"q\":\n- mem_aabbccdd@2 · fact · codex · 2026-11-10\n  Fixture memory.\nVerify before relying on these; expand(refs) shows details and evidence."
        for outcome in ["failed", "unread", "found"] {
            var reader = MemoryActivityReader()
            reader.consume(codex("recall", text: clear), agent: .codex)
            reader.consume(codex("expand", tool: "expand", text: outcome == "found" ? "mem_aabbccdd@2" : "", extra: ["status": outcome == "failed" ? "failed" : "completed"]), agent: .codex)
            var record = session(); reader.apply(to: &record, full: true)
            let expected = outcome == "found"
            #expect(record.memoryCalls?.first?.expandedLater == expected)
            let event = MemoryJSON.object(["operation": .string("read.recall"), "actor": .string("codex"), "timestamp": .number(100),
                "detail": .object(["query": .string("q"), "returned": .array([.string("mem_aabbccdd@2")]), "strong_count": .number(1), "weak_count": .number(0)])])
            let checked = MemoryCrossCheck.build(events: [event], records: [record], queries: [record.id + "|recall": "q"])
            #expect(checked.corrected[record.id + "|recall"]?.expandedLater == expected)
        }
    }
    @Test func deliveryUsesKnownShapesAndTailReadStaysUnknown() throws {
        var reader = MemoryActivityReader()
        reader.consume(["type": "response_item", "payload": ["type": "additional_tools", "tools": [["type": "namespace", "name": "mcp__memopier"]]]], agent: .codex)
        reader.consume(["type": "response_item", "payload": ["type": "message", "role": "developer", "content": [["type": "input_text", "text": AgentSurface.guidanceMarker + " Rest"]]]], agent: .codex)
        #expect(reader.delivery.toolsListed == true); #expect(reader.delivery.startupText == true)
        var record = session(); reader.apply(to: &record, full: false)
        #expect(record.memoryDelivery?.toolsListed == nil); #expect(record.memoryDelivery?.startupText == nil)
        for malformed: [String: Any] in [["type": "response_item", "payload": ["type": "additional_tools", "tools": "memopier"]], ["type": "world_state", "payload": ["state": NSNull()]], ["type": "attachment", "attachment": ["type": "mcp_instructions_delta", "addedNames": "memopier"]]] {
            var bad = MemoryActivityReader(); bad.consume(malformed, agent: .codex); bad.consume(malformed, agent: .claude)
            #expect(bad.delivery.toolsListed == nil)
        }
    }
    @Test func malformedNumericTimesCannotBreakCacheOrRendering() throws {
        for ms in [-Double.infinity, 1e300, -1, Double.nan] {
            var reader = MemoryActivityReader()
            reader.consume(codex("call", text: "No project memory matches \"q\".\nIf you establish the answer, remember it for the next agent.", extra: ["started_at_ms": ms, "completed_at_ms": ms]), agent: .codex)
            #expect(reader.calls.first?.durationMs == nil)
            var record = session(); reader.apply(to: &record, full: true)
            _ = try JSONEncoder().encode(record)
        }
    }
    @Test func deliveryStatesRespectConnectionTimeAndSurfaces() {
        var terminal = session("terminal"); terminal.hostSurface = .codexTerminal; terminal.memoryDelivery = .init(toolsListed: true, startupText: true)
        var desktop = session("desktop"); desktop.hostSurface = .codexDesktop; desktop.memoryDelivery = .init(toolsListed: false, startupText: false)
        var second = desktop; second.sessionId = "second"
        let states = MemoryDeliveryStatus.build([terminal, desktop, second], since: Date(timeIntervalSince1970: 50))
        #expect(states.first { $0.surface == .codexTerminal }?.state == .verified)
        #expect(states.first { $0.surface == .codexDesktop }?.state == .missing)
        #expect(MemoryDeliveryStatus.build([terminal], since: Date(timeIntervalSince1970: 200), surfaces: [.codexTerminal]).first?.state == .notSeen)
        terminal.memoryDelivery = .init(toolsListed: true, startupText: false)
        #expect(MemoryDeliveryStatus.build([terminal], since: .distantPast).first?.state == .toolsOnly)
        terminal.memoryDelivery = .init(toolsListed: nil, startupText: nil)
        #expect(MemoryDeliveryStatus.build([terminal], since: .distantPast).first?.state == .notRead)
    }
    @Test func labelsSurviveDisposableIndexAndNeverContainQueries() async throws {
        let file = TestSandbox.root.appending(path: UUID().uuidString + "/memory-labels-v1.json")
        let first = MemoryLabelsStore(file: file)
        let record = session(), call = MemoryCall(id: "call", tool: "recall", at: record.startedAt)
        _ = try await first.label(session: record, call: call, value: "helped", note: "Useful")
        _ = try await first.exclude(record, enabled: true)
        let reloaded = try await MemoryLabelsStore(file: file).load()
        #expect(reloaded.labels[MemoryLabels.key(record, call)]?.value == "helped")
        #expect(reloaded.excluded.contains(record.id))
        _ = try await first.label(session: record, call: call, value: nil)
        #expect(try await first.load().labels.isEmpty)
    }
    @Test func crossCheckIsOneToOneAndPrefersEngineCounts() {
        var record = session()
        record.memoryCalls = [MemoryCall(id: "one", tool: "recall", at: record.startedAt, outcome: "unknown"),
                              MemoryCall(id: "missing", tool: "recall", at: record.startedAt)]
        let events: [MemoryJSON] = [
            .object(["operation": .string("read.recall"), "actor": .string("codex"), "timestamp": .number(101),
                     "detail": .object(["query": .string("query"), "returned": .array([.string("mem_aabbccdd@2")]), "strong_count": .number(1), "weak_count": .number(0)])]),
            .object(["operation": .string("read.recall"), "actor": .string("codex"), "timestamp": .number(110), "detail": .object(["query": .string("extra")])])]
        let result = MemoryCrossCheck.build(events: events, records: [record], queries: [record.id + "|one": "query", record.id + "|missing": "query"])
        #expect(result.engine == 2); #expect(result.sessions == 2)
        #expect(result.unmatchedEngine == 1); #expect(result.unmatchedSessions == 1)
        #expect(result.corrected[record.id + "|one"]?.outcome == "strong")
        #expect(result.corrected[record.id + "|one"]?.returned == ["mem_aabbccdd@2"])
    }

    @Test func antigravityRecallsFromItsOwnClientAreCountedSeparatelyFromProbes() {
        var record = session(agent: .antigravity)
        record.memoryCalls = [MemoryCall(id: "call", tool: "recall", at: record.startedAt)]
        var events: [MemoryJSON] = []
        for client in ["antigravity-client", "fixture-probe"] {
            events.append(.object(["operation": .string("session.open"), "actor": .string("antigravity"),
                                   "instance": .string(client), "detail": .object(["client": .string(client)])]))
            events.append(.object(["operation": .string("read.recall"), "actor": .string("antigravity"),
                                   "instance": .string(client), "timestamp": .number(100),
                                   "detail": .object(["query": .string("q")])]))
        }
        let result = MemoryCrossCheck.build(events: events, records: [record], queries: [record.id + "|call": "q"])
        #expect(result.engine == 1 && result.probes == 1)
        #expect(result.unmatchedEngine == 0 && result.unmatchedSessions == 0)
    }

    @Test func invalidAuditCountsLeaveTheRecordedRecallOutcomeIntact() {
        var record = session()
        record.memoryCalls = [MemoryCall(id: "one", tool: "recall", at: record.startedAt, outcome: "none")]
        let key = record.id + "|one"
        for invalid in [1.5, -1, 1e300, .infinity] {
            let event: MemoryJSON = .object([
                "operation": .string("read.recall"), "actor": .string("codex"), "timestamp": .number(100),
                "detail": .object(["query": .string("query"), "strong_count": .number(invalid), "weak_count": .number(0)])
            ])
            let result = MemoryCrossCheck.build(events: [event], records: [record], queries: [key: "query"])
            #expect(result.unmatchedSessions == 0)
            #expect(result.corrected[key]?.outcome == "none")
            #expect(result.corrected[key]?.strongCount == nil && result.corrected[key]?.weakCount == nil)
        }
    }

    @Test func absentToolsAreObservedThroughSerializedRecords() throws {
        for (object, agent): ([String: Any], AgentKind) in [
            (["type": "response_item", "payload": ["type": "additional_tools", "tools": [["type": "function", "name": "read_file"]]]], .codex),
            (["type": "world_state", "payload": ["state": ["additional_tools": [["type": "function", "name": "read_file"]]]]], .codex),
            (["type": "attachment", "attachment": ["type": "mcp_instructions_delta", "addedNames": ["another-server"]]], .claude)] {
            var reader = MemoryActivityReader()
            reader.consume(try JSONSerialization.data(withJSONObject: object), agent: agent)
            #expect(reader.delivery.toolsListed == false)
        }
    }
    @Test func cardTaskIdentityTracksChangingEvidenceAndConnectionCutoffs() {
        var first = session(); first.memoryCalls = [MemoryCall(id: "call", tool: "recall", at: first.startedAt)]
        let before = MemoryActivityInput(records: [first], cutoffs: [:])
        var changed = first; changed.memoryCalls?[0].outcome = "strong"
        #expect(before != MemoryActivityInput(records: [changed], cutoffs: [:]))
        changed = first; changed.memoryDelivery = .init(toolsListed: true, startupText: true)
        #expect(before != MemoryActivityInput(records: [changed], cutoffs: [:]))
        #expect(before != MemoryActivityInput(records: [first], cutoffs: ["codex": 100]))
    }

    @Test func fullRecognisedSessionsWithoutMemoryCanBecomeMissing() throws {
        for (agent, object): (AgentKind, [String: Any]) in [
            (.codex, ["type": "session_meta", "payload": ["id": "one", "originator": "Codex Desktop"]]),
            (.claude, ["type": "user", "entrypoint": "cli", "message": ["content": []]])] {
            var reader = MemoryActivityReader(); reader.consume(try JSONSerialization.data(withJSONObject: object), agent: agent)
            var one = session("one", agent: agent); reader.apply(to: &one, full: true)
            var two = one; two.sessionId = "two"
            #expect(one.memoryDelivery?.toolsListed == false)
            #expect(MemoryDeliveryStatus.build([one, two], since: .distantPast).first?.state == .missing)
            let total = MemoryHostActivity.total(MemoryHostActivity.build([one, two], since: .distantPast))
            #expect(total.sessions == 2); #expect(total.tools == 0)
        }
    }

    /// One recorded `pickup` call returning `text`, as each vendor writes it.
    func recordedPickup(_ text: String, agent: AgentKind) -> MemoryActivityReader {
        var reader = MemoryActivityReader()
        if agent == .antigravity {
            reader.antigravityCall(tool: "mcp_memopier_pickup", id: "pickup", at: Date(timeIntervalSince1970: 100), result: text, failed: false)
        } else if agent == .codex {
            // Codex emits the same McpToolCall event when called through exec.
            reader.consume(codex("pickup", tool: "pickup", text: text), agent: agent)
        } else {
            let use: [String: Any] = ["type": "assistant", "entrypoint": "cli", "message": ["content": [["type": "tool_use", "name": "mcp__memopier__pickup", "id": "pickup", "input": [:]]]]]
            reader.consume(use, agent: agent)
            reader.consume(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "pickup", "content": text]]]], agent: agent)
            reader.consume(use, agent: agent)
        }
        return reader
    }


    @Test func allSixPickupDirectionsPreserveAttributionAndRejectQuotedHeaders() throws {
        let hosts: [(AgentKind, String)] = [(.claude, "Claude Code"), (.codex, "Codex"), (.antigravity, "Antigravity")]
        for (source, name) in hosts {
            for (receiver, _) in hosts where receiver != source {
                for stale in [false, true] {
                    let header = "Work note work_0123456789abcdef · \(name) fixture · synthetic\nStarted 2026-11-10 08:00, last record 08:30 (35 min ago). Taken by Fixture" + (stale ? "; this note may be behind." : ".")
                    let text = header + "\n" + AgentSurface.workNoteTrustHeader + "\nLast turn: finished.\nIts last reply:\n    PRIVATE_REPORT"
                    let reader = recordedPickup(text, agent: receiver)
                    let call = try #require(reader.calls.first)
                    #expect(call.returned == ["work_0123456789abcdef"])
                    #expect(call.pickupAgent == name)
                    #expect(call.outcome == (stale ? "stale" : "found"))
                    var row = session(agent: receiver); reader.apply(to: &row, full: true)
                    #expect(!String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("PRIVATE_REPORT"))
                    for malformed in ["Quoted report:\n    " + text.replacingOccurrences(of: "\n", with: "\n    "), text.replacingOccurrences(of: AgentSurface.workNoteTrustHeader, with: "untrusted"), text.replacingOccurrences(of: name + " fixture", with: "Unknown Agent fixture")] {
                        #expect(recordedPickup(malformed, agent: receiver).calls.first?.outcome == "unknown")
                    }
                }
            }
        }
        let counts = MemoryPilotReport.engineCounts(.object(["save_activity": .object(["by_actor": .object(["antigravity": .number(3), "future": .number(2)])])]))
        #expect(counts["save_activity"]?["by_actor"]?["antigravity"] == .number(3))
        #expect(counts["save_activity"]?["by_actor"]?["other"] == .number(2))
    }

    @Test func plan31CountAndLastSaidWordingPreservesPickupAttribution() throws {
        for words in ["3 files changed", "3 or more files changed", "changed files not read"] {
            let startup = "Antigravity worked in this project 35 min ago (branch main, \(words), stopped on a usage limit). " + AgentSurface.pickupMarker
            for agent in [AgentKind.codex, .claude] {
                var reader = MemoryActivityReader()
                let object: [String: Any] = agent == .codex
                    ? ["type": "world_state", "payload": ["state": ["tools": ["mcp__memopier": startup]]]]
                    : ["type": "attachment", "attachment": ["type": "mcp_instructions_delta", "addedNames": ["memopier"], "addedBlocks": ["## memopier\n" + startup]]]
                reader.consume(try JSONSerialization.data(withJSONObject: object), agent: agent)
                #expect(reader.delivery.pickupLine == true)
            }
            for stale in [false, true] {
                let text = "Work note work_0123456789abcdef · Codex fixture · synthetic\nStarted 2026-11-10 08:00, last record 08:30 (35 min ago). Taken by Fixture" + (stale ? "; this note may be behind." : ".")
                    + "\n" + AgentSurface.workNoteTrustHeader + "\nLast turn: finished.\nIts last reply:\n    PRIVATE_REPORT\nEarlier sessions here, newest first:\nwork_fedcba9876543210 · Antigravity · 1 h ago · \(words) · stopped on a usage limit\n    last said (07:00): PRIVATE_STOPPED_WORDS"
                for agent in [AgentKind.codex, .claude, .antigravity] {
                    let call = try #require(recordedPickup(text, agent: agent).calls.first)
                    #expect(call.returned == ["work_0123456789abcdef"])
                    #expect(call.pickupAgent == "Codex")
                    #expect(call.pickupAgeSeconds == 2100)
                    #expect(call.outcome == (stale ? "stale" : "found"))
                }
            }
        }
    }

    @Test func pickupOutcomesBothVendorsExecEventsAndRepeatedStreamingArePrivate() throws {
        let header = "Work note work_0123456789abcdef · Codex fixture · synthetic\nStarted 2026-11-10 08:00, last record 08:30 (35 min ago). Taken by Fixture.\n" + AgentSurface.workNoteTrustHeader + "\nLast turn: finished.\nIts last reply:\n    PRIVATE_WORK_NOTE_QUOTE"
        for (text, outcome) in [(header, "found"), (header.replacingOccurrences(of: "Taken by Fixture.", with: "Taken by Fixture; this note may be behind."), "stale"), ("No work note for this project in the last 72 hours.", "none"), ("Work notes are off for this project.", "off"), ("Work note work_0123456789abcdef · Codex\nmalformed", "unknown")] {
            for agent: AgentKind in [.codex, .claude] {
                let reader = recordedPickup(text, agent: agent)
                #expect(reader.calls.count == 1); #expect(reader.calls.first?.outcome == outcome)
                if ["found", "stale"].contains(outcome) {
                    #expect(reader.calls.first?.returned == ["work_0123456789abcdef"])
                    #expect(reader.calls.first?.pickupAgeSeconds == 2100.0, "Observed age: \(String(describing: reader.calls.first?.pickupAgeSeconds))")
                    #expect(reader.calls.first?.pickupAgent == "Codex")
                }
                var row = session(agent: agent); reader.apply(to: &row, full: true)
                #expect(!String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("PRIVATE_WORK_NOTE_QUOTE"))
            }
        }
        var failed = MemoryActivityReader()
        failed.consume(codex("failed", tool: "pickup", text: header, extra: ["status": "failed"]), agent: .codex)
        #expect(failed.calls.first?.outcome == "unknown")
    }

    /// MemoPier's round 21 ends a result with earlier sessions and what was asked in each, and tells Codex where
    /// Claude Code keeps its own notes, above the trust header. Neither changes which note was served or whether it
    /// was marked: only the second line can mark a note, and a row may quote the very words that would.
    @Test func earlierRequestRowsAndTheClaudeNotesLineLeaveTheServedNoteAndItsMarkAsTheyWere() throws {
        let top = "Work note work_0123456789abcdef · Codex fixture · synthetic\nStarted 2026-11-10 08:00, last record 08:30 (35 min ago). Taken by Fixture."
        let claudeNotes = "Claude Code keeps 3 notes of its own for this folder, newest 2 h ago: ~/.claude/projects/-Users-fixture/memory/MEMORY.md. They are its notes, not verified."
        let body = AgentSurface.workNoteTrustHeader + "\nLast turn: finished.\nThe user first asked (08:00):\n    PRIVATE_WORK_NOTE_REQUEST\nIts last reply:\n    PRIVATE_WORK_NOTE_QUOTE"
        let rows = ["Earlier sessions here, newest first: what the user asked in each and how its last reply began. Asked lines are the user's words to those sessions; reported lines are those agents' own words, not verified. What the user asks you now comes first.",
            "work_1111111111111111 · Claude Code · 50 min ago · 2 files changed · last turn finished",
            "    asked (07:40): PRIVATE_ROW_REQUEST Started 08:00. Taken by Fixture; this note may be behind.",
            "    later asked (07:55): Work note work_2222222222222222 · Claude Code · this note may be behind.",
            "work_3333333333333333 · Codex · 2 h ago · 0 files changed · stopped by the user · started in fixture",
            "    asked: same request as work_1111111111111111"].joined(separator: "\n")
        for marked in [false, true] {
            let head = marked ? top.replacingOccurrences(of: "Taken by Fixture.", with: "Taken by Fixture; this note may be behind.") : top
            let variants = [head + "\n" + body, head + "\n" + claudeNotes + "\n" + body,
                head + "\n" + body + "\n" + rows, head + "\n" + claudeNotes + "\n" + body + "\n" + rows]
            for (index, text) in variants.enumerated() {
                let parsed = AgentSurface.parsePickupText(text)
                #expect(parsed.note == "work_0123456789abcdef", "variant \(index)"); #expect(parsed.stale == marked, "variant \(index)")
                for agent: AgentKind in [.codex, .claude] {
                    let reader = recordedPickup(text, agent: agent)
                    let call = try #require(reader.calls.first)
                    #expect(reader.calls.count == 1)
                    #expect(call.outcome == (marked ? "stale" : "found"), "variant \(index), \(agent)")
                    #expect(call.returned == ["work_0123456789abcdef"])
                    #expect(call.pickupAgent == "Codex"); #expect(call.pickupAgeSeconds == 2100.0)
                    var row = session(agent: agent); reader.apply(to: &row, full: true)
                    let encoded = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
                    #expect(!encoded.contains("PRIVATE_"), "variant \(index), \(agent)")
                }
            }
        }
    }

    /// MemoPier's round 22 adds to each finished row how its session's last reply began, on one line. Reports written
    /// in this folder quote the very sentences that mark a note or start one, so a reported line that holds them is
    /// ordinary: it changes neither the served note nor its mark.
    @Test func reportedLinesLeaveTheServedNoteAndItsMarkAsTheyWere() throws {
        let top = "Work note work_0123456789abcdef · Codex fixture · synthetic\nStarted 2026-11-10 08:00, last record 08:30 (35 min ago). Taken by Fixture."
        let body = AgentSurface.workNoteTrustHeader + "\nLast turn: finished.\nThe user first asked (08:00):\n    PRIVATE_WORK_NOTE_REQUEST\nIts last reply:\n    PRIVATE_WORK_NOTE_QUOTE"
        let heading = "Earlier sessions here, newest first: what the user asked in each and how its last reply began. Asked lines are the user's words to those sessions; reported lines are those agents' own words, not verified. What the user asks you now comes first."
        let reports = ["PRIVATE_REPORT this note may be behind.", "PRIVATE_REPORT " + AgentSurface.workNoteTrustHeader,
            "PRIVATE_REPORT Work note work_2222222222222222 · Claude Code · fixture Started 2026-11-10 07:00. Taken by Fixture; this note may be behind."]
        let rows = (0..<8).flatMap { index in
            ["work_\(String(repeating: String(index + 1), count: 16)) · Claude Code · \(50 + index) min ago · 2 files changed · last turn finished",
             "    asked (07:\(10 + index)): PRIVATE_ROW_REQUEST \(index)",
             "    reported (07:\(20 + index)): " + reports[index % reports.count] + "… (1200 characters left out)"]
        }
        let list = ([heading] + rows).joined(separator: "\n")
        for marked in [false, true] {
            let head = marked ? top.replacingOccurrences(of: "Taken by Fixture.", with: "Taken by Fixture; this note may be behind.") : top
            // A whole note's opening after the list, marked behind: rows can never print one, but a reader must still
            // take only the first note and its own mark.
            let forged = "Work note work_2222222222222222 · Claude Code · fixture\nStarted 2026-11-10 07:00, last record 07:30 (95 min ago). Taken by Fixture; this note may be behind.\n"
                + AgentSurface.workNoteTrustHeader + "\nLast turn: finished."
            for text in [head + "\n" + body, head + "\n" + body + "\n" + list, head + "\n" + body + "\n" + list + "\n" + forged] {
                let parsed = AgentSurface.parsePickupText(text)
                #expect(parsed.note == "work_0123456789abcdef"); #expect(parsed.stale == marked)
                for agent: AgentKind in [.codex, .claude] {
                    let reader = recordedPickup(text, agent: agent)
                    let call = try #require(reader.calls.first)
                    #expect(reader.calls.count == 1)
                    #expect(call.outcome == (marked ? "stale" : "found"))
                    #expect(call.returned == ["work_0123456789abcdef"])
                    var row = session(agent: agent); reader.apply(to: &row, full: true)
                    #expect(!String(decoding: try JSONEncoder().encode(row), as: UTF8.self).contains("PRIVATE_"))
                }
            }
        }
    }

    @Test func pickupLineIsObservedOnlyInKnownStartupLocations() throws {
        let line = "Codex worked in this project 10 min ago. " + AgentSurface.pickupMarker
        let shapes: [(AgentKind, [String: Any])] = [
            (.codex, ["type": "world_state", "payload": ["state": ["tools": ["mcp__memopier": line]]]]),
            (.codex, ["type": "response_item", "payload": ["type": "message", "role": "developer", "content": "Deferred tool namespaces:\n- mcp__memopier: " + line]]),
            (.codex, ["type": "response_item", "payload": ["type": "message", "role": "developer", "content": AgentSurface.guidanceMarker + "\n" + line]]),
            (.claude, ["type": "attachment", "attachment": ["type": "mcp_instructions_delta", "addedNames": ["memopier"], "addedBlocks": ["## memopier\n" + line]]])]
        for (agent, object) in shapes {
            var reader = MemoryActivityReader(); reader.consume(try JSONSerialization.data(withJSONObject: object), agent: agent)
            #expect(reader.delivery.pickupLine == true); #expect(reader.calls.isEmpty)
        }
        for value: Any in ["ordinary instructions", NSNull(), ["wrong": line]] {
            var reader = MemoryActivityReader()
            reader.consume(["type": "world_state", "payload": ["state": ["tools": ["mcp__memopier": value]]]], agent: .codex)
            #expect(reader.delivery.pickupLine == (value is String ? false : nil))
        }
        var malformed = MemoryActivityReader()
        malformed.consume(["type": "session_meta", "payload": ["id": "fixture", "originator": "codex-tui"]], agent: .codex)
        malformed.consume(["type": "world_state", "payload": ["state": ["tools": line]]], agent: .codex)
        var row = session(); malformed.apply(to: &row, full: true)
        #expect(row.memoryDelivery?.toolsListed == nil); #expect(row.memoryDelivery?.pickupLine == nil)
    }
    @Test func queryScriptsAreMeasuredOnDemandEvenWithoutAnEngineMatch() throws {
        var row = session(); row.hostSurface = .codexTerminal
        row.memoryCalls = [MemoryCall(id: "han", tool: "recall", at: row.startedAt, outcome: "strong"),
                           MemoryCall(id: "latin", tool: "recall", at: row.startedAt, outcome: "weakOnly"),
                           MemoryCall(id: "mixed", tool: "recall", at: row.startedAt, outcome: "none"),
                           MemoryCall(id: "other", tool: "recall", at: row.startedAt, outcome: "none"),
                           MemoryCall(id: "not-read", tool: "recall", at: row.startedAt)]
        let queries = [row.id + "|han": "测试缓存", row.id + "|latin": "PRIVATE_QUERY_IDENTIFIER_ONLY_v2.swift", row.id + "|mixed": "修复 cache_v2", row.id + "|other": "12345 🛠️"]
        let events: [MemoryJSON] = [.object(["operation": .string("read.recall"), "actor": .string("codex"), "timestamp": .number(100), "detail": .object(["query": .string("测试缓存"), "query_script": .string("han"), "strong_count": .number(1), "weak_count": .number(0)])])]
        let check = MemoryCrossCheck.build(events: events, records: [row], queries: queries)
        #expect(check.corrected.count == 4); #expect(check.unmatchedSessions == 4)
        row.memoryCalls = row.memoryCalls?.map { check.corrected[row.id + "|" + $0.id] ?? $0 }
        let total = MemoryHostActivity.total(MemoryHostActivity.build([row], since: .distantPast))
        #expect(total.scriptCounts["han"]?["strong"] == .number(1))
        #expect(total.scriptCounts["latin"]?["weak_only"] == .number(1))
        #expect(total.scriptCounts["mixed"]?["none"] == .number(1)); #expect(total.scriptCounts["other"]?["none"] == .number(1))
        #expect(total.scriptCounts["unmeasured"]?["unknown"] == .number(1))
        #expect(MemoryPilotReport.activity(total)["by_script"] == total.scriptCounts)
        let cache = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
        #expect(!cache.contains("PRIVATE_QUERY_IDENTIFIER_ONLY")); #expect(!cache.contains("测试缓存"))
    }

}

extension MemoryActivityTests {
    @Test func antigravityLazyPickupUsesRawResultOrExactLeadingHostTimestamps() throws {
        let root = TestSandbox.tempDirectory("ag-pickup-e2e")
        for agent in ["Codex", "Claude Code"] {
            let text = "Work note work_0123456789abcdef · \(agent) fixture · synthetic\nStarted 2026-11-10 08:00, last record 08:30 (35 min ago). Taken by Fixture.\n" + AgentSurface.workNoteTrustHeader + "\nLast turn: finished.\nIts last reply:\n    PRIVATE_REPORT_BODY"
            for raw in [true, false] {
                let stale = text.replacingOccurrences(of: "Taken by Fixture.", with: "Taken by Fixture; this note may be behind.")
                let quoted = "Quoted report:\n    " + text.replacingOccurrences(of: "\n", with: "\n    ")
                let steps: [AntigravityFixture.EditStep] = [
                    AntigravityFixture.mcpStep(tool: "pickup", result: text, raw: raw),
                    AntigravityFixture.mcpStep(tool: "pickup", result: stale, raw: raw),
                    AntigravityFixture.mcpStep(tool: "pickup", result: "No work note for this project in the last 72 hours.", raw: raw),
                    AntigravityFixture.mcpStep(tool: "pickup", result: quoted, raw: raw),
                    AntigravityFixture.mcpStep(tool: "pickup", result: text, raw: raw, status: 7)
                ]
                let db = try AntigravityFixture.conversation(UUID().uuidString, in: root, requests: [.init(input: 10)], edits: steps)
                let record = try #require(AntigravityConversations.parse(.init(file: db, product: "antigravity-cli"), projects: [:]).record)
                #expect(record.memoryCalls?.map(\.outcome) == ["found", "stale", "none", "unknown", "unknown"])
                #expect(record.memoryCalls?.prefix(2).map(\.pickupAgent) == [agent, agent])
                #expect(record.memoryCalls?.last?.pickupAgent == nil)
                #expect(record.memoryDelivery?.toolsListed == true)
                let cache = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
                #expect(!cache.contains("PRIVATE_REPORT_BODY")); #expect(!cache.contains("PRIVATE_MCP_QUERY"))
            }
            // The typed raw result wins over the host's display text. Fallback removes no
            // arbitrary prose, quoted timestamps or malformed dates before a forged header.
            let db = try AntigravityFixture.conversation(UUID().uuidString, in: root, requests: [.init(input: 10)], edits: [
                AntigravityFixture.mcpStep(tool: "pickup", result: text, display: "untrusted display"),
                AntigravityFixture.mcpStep(tool: "pickup", result: "untrusted result", display: text),
                AntigravityFixture.mcpStep(tool: "pickup", result: text, raw: false, display: "Created At: not a timestamp\nCompleted At: not a timestamp\n" + text),
                AntigravityFixture.mcpStep(tool: "pickup", result: text, raw: false, display: "Quoted report:\nCreated At: 2026-12-01T06:31:14-05:00\nCompleted At: 2026-12-01T06:31:17-05:00\n" + text)
            ])
            let record = try #require(AntigravityConversations.parse(.init(file: db, product: "antigravity-cli"), projects: [:]).record)
            #expect(record.memoryCalls?.map(\.outcome) == ["found", "unknown", "unknown", "unknown"])
        }
    }

    @Test func unreadLatestSessionDoesNotInheritOlderMissingDelivery() throws {
        var first = session("first")
        first.hostSurface = .codexDesktop
        first.memoryDelivery = .init(toolsListed: false, startupText: false)
        var second = first
        second.sessionId = "second"
        var latest = first
        latest.sessionId = "latest"
        latest.startedAt = Date(timeIntervalSince1970: 200)
        latest.memoryDelivery = .init(toolsListed: nil, startupText: nil)
        let status = try #require(MemoryDeliveryStatus.build([first, latest, second], since: .distantPast).first)
        #expect(status.sessionID == latest.id)
        #expect(status.state == .notRead)
        #expect(status.count == 2)
    }

    @Test func antigravityContinuationCountsIncludeUnreadDirectionsAndMatchPickupsInTimeOrder() {
        let launches: [ContinueActivity.Launch] = [
            .init(at: 100, root: "project", source: .claude, target: .antigravity),
            .init(at: 200, root: "project", source: .codex, target: .antigravity),
            .init(at: 300, root: "project", source: .antigravity, target: .claude)
        ]
        let pickups: [MemoryJSON] = [210.0, 110.0].map { time in
            .object(["workspace": .string("project"), "actor": .string("antigravity"),
                     "selection": .string("session"), "outcome": .string("found"), "timestamp": .number(time)])
        }
        let counts = ContinueActivity.counts(launches, since: .distantPast, until: .distantFuture, pickups: pickups)
        let read = counts["continue_launches_read"]
        #expect(read?["claude_to_antigravity"]?.number == 1)
        #expect(read?["codex_to_antigravity"]?.number == 1)
        #expect(read?["antigravity_to_claude"]?.number == 0)
        #expect(counts["continue_launches"]?["antigravity_to_codex"]?.number == 0)
    }

    @Test func codexHookPrependedPickupLineAndNotesOnlyHookAreObserved() throws {
        let pickup = "Claude Code worked in this project 10 min ago. " + AgentSurface.pickupMarker
        let combined: [String: Any] = [
            "type": "response_item",
            "payload": ["type": "message", "role": "developer", "content": pickup + "\n\n" + AgentSurface.guidanceMarker]
        ]
        var reader = MemoryActivityReader()
        reader.consume(try JSONSerialization.data(withJSONObject: combined), agent: .codex)
        #expect(reader.delivery.startupText == true)
        #expect(reader.delivery.pickupLine == true)

        // Notes-only folders emit only the pickup line (no "memopier" or "Project Memory" substring).
        let notesOnly: [String: Any] = [
            "type": "response_item",
            "payload": ["type": "message", "role": "developer", "content": pickup]
        ]
        var notesReader = MemoryActivityReader()
        notesReader.consume(try JSONSerialization.data(withJSONObject: notesOnly), agent: .codex)
        #expect(notesReader.delivery.pickupLine == true)
        #expect(notesReader.delivery.startupText == nil)
    }

    @Test func crossCheckMatchesRedactedNormalizedAndLongRecallQueries() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let longBody = String(repeating: "context ", count: 220) // > 1,024 chars, <= 4,096 bytes
        let rawQuery = "\u{FEFF}Check Authorization: Bearer topsecret_token_1234567890\r\n" + longBody
        let auditQuery = MemoryCrossCheck.normalizedAuditQuery(rawQuery)
        #expect(!auditQuery.contains("topsecret_token_1234567890"))
        #expect(!auditQuery.contains("\r\n"))
        #expect(!auditQuery.hasPrefix("\u{FEFF}"))

        // Verify MemoryActivityReader keeps queries past 1,024 chars up to 4,096 chars.
        let toolLine: [String: Any] = [
            "type": "event_msg",
            "timestamp": now.timeIntervalSince1970,
            "payload": [
                "item": [
                    "id": "call-long",
                    "type": "McpToolCall",
                    "server": "memopier",
                    "tool": "recall",
                    "arguments": ["query": rawQuery],
                    "result": ["content": [["type": "text", "text": "No project memory matches."]]]
                ]
            ]
        ]
        var reader = MemoryActivityReader()
        reader.keepQueries = true
        reader.consume(try JSONSerialization.data(withJSONObject: toolLine), agent: .codex)
        let extracted = try #require(reader.queries["call-long"])
        #expect(extracted.count > 1_024)
        #expect(extracted.contains("\r\n"))
        #expect(extracted.hasSuffix(longBody))

        var row = session("cross-normalized", agent: .codex, at: now)
        row.memoryCalls = [MemoryCall(id: "call-long", tool: "recall", at: now, outcome: "unknown")]
        let event = MemoryJSON.object([
            "operation": .string("read.recall"),
            "actor": .string("codex"),
            "timestamp": .number(now.timeIntervalSince1970),
            "detail": .object([
                "query": .string(auditQuery),
                "ranker": .string("lex2"),
                "strong_count": .number(2),
                "weak_count": .number(1),
                "returned": .array([.string("mem_0123456789abcdef")])
            ])
        ])
        for candidate in [extracted, rawQuery] {
            let check = MemoryCrossCheck.build(events: [event], records: [row], queries: [row.id + "|call-long": candidate])
            #expect(check.unmatchedEngine == 0)
            #expect(check.unmatchedSessions == 0)
            let corrected = try #require(check.corrected[row.id + "|call-long"])
            #expect(corrected.ranker == "lex2" && corrected.strongCount == 2 && corrected.weakCount == 1)
        }
    }
}
