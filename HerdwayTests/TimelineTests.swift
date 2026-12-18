import Testing
import Foundation
@testable import Herdway

/// Regressions for T3 of `docs/PRIORITIES-5.md`: the per-request split of a session's context.
///
/// One fixture per part of the split, each written so the pair's growth is the part's own size — a dropped
/// part shows up as a missing band and a wrong residual, not as a rounding difference. Every fixture is
/// written under `TestSandbox.tempDirectory(_:)`; nothing reads the user's home or the repository's own
/// sources, which would stall the suite behind a macOS folder-consent dialog nobody is there to answer.
@Suite(.sandboxedWrites)
struct TimelineTests {

    // MARK: Fixtures

    /// A pinned calibration, so a fixture asserts against a stated ratio rather than against whatever this
    /// Mac's own transcripts measure on the day the suite runs. Both tools clear `minimumPairs`.
    static let pinned: ToolTokenCalibration = {
        var c = ToolTokenCalibration()
        c.perTool = ["Bash": 2.0, "Read": 2.5]
        c.pairs = ["Bash": 100, "Read": 100]
        c.totalPairs = 200
        c.overallCharsPerToken = 2.1
        c.isMeasured = true
        return c
    }()

    private func line(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: []), as: UTF8.self)
    }

    private func write(_ records: [String], ext: String = "jsonl") throws -> URL {
        let url = TestSandbox.tempDirectory("timeline").appending(path: "\(UUID().uuidString).\(ext)")
        try records.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// `stop` is the `stop_reason` only the record written after the response ended carries; the calibration
    /// takes a pair only after such a record.
    private func assistant(_ id: String, ctx: Int, output: Int, thinking: Int? = nil, text: String = "",
                           toolUse: [[String: Any]] = [], version: String = "2.1.257", effort: String? = nil,
                           stop: String? = nil) throws -> String {
        var usage: [String: Any] = ["input_tokens": 0, "cache_read_input_tokens": ctx,
                                    "cache_creation_input_tokens": 0, "output_tokens": output]
        if let thinking { usage["output_tokens_details"] = ["thinking_tokens": thinking] }
        var content: [[String: Any]] = []
        if !text.isEmpty { content.append(["type": "text", "text": text]) }
        content.append(contentsOf: toolUse)
        var message: [String: Any] = ["id": "m-\(id)", "model": "claude-opus-5", "usage": usage, "content": content]
        if let stop { message["stop_reason"] = stop }
        var record: [String: Any] = ["type": "assistant", "sessionId": "s1", "cwd": "/tmp/p", "version": version,
                                     "timestamp": "2026-09-08T10:00:00.000Z", "requestId": id, "message": message]
        if let effort { record["effort"] = effort }
        return try line(record)
    }

    private func call(_ id: String, _ name: String, _ input: [String: Any] = [:]) -> [String: Any] {
        ["type": "tool_use", "id": id, "name": name, "input": input]
    }

    private func toolResult(_ id: String, text: String) throws -> String {
        try line(["type": "user", "sessionId": "s1", "timestamp": "2026-09-08T10:00:01.000Z",
                  "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": text]]]])
    }

    private func imageResult(_ id: String, base64: String) throws -> String {
        let block: [String: Any] = ["type": "tool_result", "tool_use_id": id,
                                    "content": [["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": base64]]]]
        return try line(["type": "user", "sessionId": "s1", "timestamp": "2026-09-08T10:00:01.000Z",
                         "message": ["role": "user", "content": [block]]])
    }

    private func userText(_ text: String, isMeta: Bool = false) throws -> String {
        var record: [String: Any] = ["type": "user", "sessionId": "s1", "timestamp": "2026-09-08T10:00:02.000Z",
                                     "message": ["role": "user", "content": text]]
        if isMeta { record["isMeta"] = true }
        return try line(record)
    }

    private func attachment(type: String, snippet: String) throws -> String {
        try line(["type": "attachment", "attachment": ["type": type, "snippet": snippet]])
    }

    private func compactBoundary(trigger: String, pre: Int, post: Int, dropped: Int) throws -> String {
        try line(["type": "system", "subtype": "compact_boundary", "content": "Conversation compacted",
                  "compactMetadata": ["trigger": trigger, "preTokens": pre, "postTokens": post,
                                      "cumulativeDroppedTokens": dropped, "durationMs": 138_347]])
    }

    /// The whole path a selection takes: parse the transcript into a record, then split it.
    private func built(_ records: [String], calibration: ToolTokenCalibration? = nil) throws -> (timeline: SessionTimeline, record: SessionRecord) {
        let url = try write(records)
        let record = try #require(ClaudeTranscripts.parse(url))
        return (RequestTimeline.build(transcript: url, record: record, calibration: calibration ?? Self.pinned), record)
    }

    private func point(_ t: SessionTimeline, _ index: Int) -> RequestPoint? { t.points.first { $0.index == index } }

    private func tokens(_ t: SessionTimeline, _ index: Int, _ kind: RequestPart.Kind) -> Int {
        (point(t, index)?.parts ?? []).filter { $0.kind == kind }.reduce(0) { $0 + $1.tokens }
    }

    private func firstPart(_ t: SessionTimeline, _ index: Int, _ kind: RequestPart.Kind) -> RequestPart? {
        point(t, index)?.parts.first { $0.kind == kind }
    }

    /// A PNG header, which is all `TokenEstimator.imageDimensions` reads: the 8-byte signature, a chunk
    /// length, `IHDR`, then width and height as big-endian 32-bit integers.
    private func pngHeader(width: UInt32, height: UInt32) -> String {
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52]
        for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8((width >> UInt32(shift)) & 0xFF)) }
        for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8((height >> UInt32(shift)) & 0xFF)) }
        return Data(bytes).base64EncodedString()
    }

    private func codexRecord(_ url: URL) -> SessionRecord {
        SessionRecord(agent: .codex, sessionId: "t", projectPath: "/p", title: "t", firstPrompt: "",
                      startedAt: nil, endedAt: nil, models: ["gpt-5.1-codex"], usage: TokenUsage(), costEstimate: nil,
                      turns: 0, userMessages: 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                      agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                      contextWindow: nil, transcriptPath: url.path, transcriptBytes: FS.fileSize(url),
                      cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
    }

    // MARK: 1–5 · What the model itself produced

    /// The first bar is the context the session opened with, undecomposed. Splitting it here would be a
    /// second, unmeasured account of what `ContextForecaster` already answers.
    @Test func theBaselineIsTheFirstRequestsContext() throws {
        let (t, _) = try built([assistant("r1", ctx: 29_760, output: 100)])
        #expect(t.points.count == 1)
        let first = try #require(point(t, 1))
        #expect(first.isBaseline)
        #expect(first.context == 29_760)
        #expect(first.unattributed == 0)
        #expect(first.parts.map(\.kind) == [.baseline])
        #expect(first.parts[0].tokens == 29_760)
    }

    /// What a request wrote is what the next request pays to read. Nothing else is in this gap, so the whole
    /// of the growth is the previous request's own output.
    @Test func theAssistantsOutputBecomesTheNextRequestsInput() throws {
        let (t, _) = try built([
            try assistant("r1", ctx: 1_000, output: 3_489, text: String(repeating: "a", count: 200)),
            try assistant("r2", ctx: 4_489, output: 10),
        ])
        #expect(t.points.count == 2)
        #expect(tokens(t, 2, .said) + tokens(t, 2, .wrote) == 3_489)
        #expect(point(t, 2)?.unattributed == 0)
        #expect(t.measuredGrowth == 3_489)
        #expect(t.attributedGrowth == 3_489)
    }

    /// The vendor publishes one output total for a record. The division between what the model said and what
    /// it wrote is proportional — by the characters each block kind actually held — and its sum is exact.
    @Test func theSaidWroteSplitFollowsTheCharacterShare() throws {
        // `{"command":"<86 characters>"}` re-serialises to exactly 100 bytes.
        let input: [String: Any] = ["command": String(repeating: "x", count: 86)]
        let (t, _) = try built([
            try assistant("r1", ctx: 1_000, output: 400, text: String(repeating: "a", count: 300),
                          toolUse: [call("t1", "Bash", input)]),
            try assistant("r2", ctx: 1_400, output: 10),
        ])
        #expect(tokens(t, 2, .said) == 300)
        #expect(tokens(t, 2, .wrote) == 100)
        #expect(tokens(t, 2, .said) + tokens(t, 2, .wrote) == 400)
    }

    /// Reasoning is carried forward in full and is counted where the vendor counts it. Subtracting it from
    /// the previous request's output was measured against this Mac and is wrong: the ±10 % band collapses
    /// from 85.0 % of sessions to 44.9 %, and the corpus ratio from 1.015 to 0.874.
    @Test func reasoningIsCountedWhereTheVendorCountsIt() throws {
        let (t, _) = try built([
            try assistant("r1", ctx: 1_000, output: 4_000, thinking: 1_200, text: String(repeating: "a", count: 100)),
            try assistant("r2", ctx: 5_000, output: 10),
        ])
        #expect(tokens(t, 2, .reasoning) == 1_200)
        #expect(tokens(t, 2, .said) + tokens(t, 2, .wrote) == 2_800)
        #expect(point(t, 2)?.unattributed == 0)
        #expect(point(t, 2)?.thinkingTokens == nil, "the point carries its own counter, not the previous request's")
    }

    /// A build that wrote no thinking counter gets a named zero, never a guess. 0 of this Mac's 1,925 requests
    /// on 2.1.224 and 0 of its 12,537 on 2.1.227 carry one; 2.1.235 and later carry it on all but 11 of 35,400.
    @Test func reasoningIsNotCountedBefore_2_1_235() throws {
        let (t, _) = try built([
            try assistant("r1", ctx: 1_000, output: 4_000, text: String(repeating: "a", count: 100), version: "2.1.227"),
            try assistant("r2", ctx: 5_000, output: 10, version: "2.1.227"),
        ])
        let marker = try #require(firstPart(t, 2, .reasoningNotCounted))
        #expect(marker.tokens == 0)
        #expect(marker.label == "not counted before 2.1.235")
        #expect(tokens(t, 2, .said) + tokens(t, 2, .wrote) == 4_000)
        #expect(tokens(t, 2, .reasoning) == 0)
    }

    // MARK: 6–9 · What the tools returned

    /// A tool result converts at the ratio measured from the user's own transcripts, plus the framing charged
    /// per result.
    @Test func aToolResultConvertsAtTheCalibratedRatio() throws {
        let (t, _) = try built([
            try assistant("r1", ctx: 1_000, output: 100, toolUse: [call("t1", "Bash")]),
            try toolResult("t1", text: String(repeating: "x", count: 20_000)),
            try assistant("r2", ctx: 11_130, output: 10),
        ])
        let part = try #require(firstPart(t, 2, .toolResult))
        #expect(part.tokens == Self.pinned.tokens(chars: 20_000, results: 1, tool: "Bash"))
        #expect(part.tokens == 10_030, "20,000 characters at the pinned 2.0 plus 30 tokens of framing")
        #expect(part.label == "Bash")
        #expect(part.path == nil)
    }

    /// The part names the file the model asked for, and the record keeps the same read for the questions that
    /// span sessions.
    @Test func aToolResultCarriesTheFilePathTheModelAskedFor() throws {
        let path = "/tmp/p/docs/14-optimization-plan.md"
        let (t, record) = try built([
            try assistant("r1", ctx: 1_000, output: 100, toolUse: [call("t1", "Read", ["file_path": path])]),
            try toolResult("t1", text: String(repeating: "x", count: 5_000)),
            try assistant("r2", ctx: 3_130, output: 10),
        ])
        let part = try #require(firstPart(t, 2, .toolResult))
        #expect(part.path == path)
        #expect(part.label == "Read")
        #expect(record.fileReads[path]?.reads == 1)
        #expect(record.fileReads[path]?.chars == 5_000)
    }

    /// An Edit names a `file_path` too, and is not a read of it: its result is a confirmation, not the file —
    /// a median 188 characters on this Mac against Read's 1,802. Counting Edits as reads turned this Mac's
    /// most re-read plan document from 18 reads into 115, which is the number the re-read finding states.
    @Test func anEditIsNotARead() throws {
        let path = "/tmp/p/docs/00-MASTER-PLAN.md"
        let (t, record) = try built([
            try assistant("r1", ctx: 1_000, output: 100, toolUse: [call("t1", "Edit", ["file_path": path])]),
            try toolResult("t1", text: "The file has been updated."),
            try assistant("r2", ctx: 1_200, output: 10),
        ])
        #expect(record.fileReads[path] == nil)
        // The part still names the file, so the chart's click target and Reveal still work.
        #expect(firstPart(t, 2, .toolResult)?.path == path)
    }

    /// An image is billed by its patch grid, not by the length of its base64.
    @Test func anImageCostsItsPatchGrid() throws {
        let (t, _) = try built([
            try assistant("r1", ctx: 1_000, output: 100, toolUse: [call("t1", "Read", ["file_path": "/tmp/p/shot.png"])]),
            try imageResult("t1", base64: pngHeader(width: 560, height: 280)),
            try assistant("r2", ctx: 1_300, output: 10),
        ])
        let image = try #require(firstPart(t, 2, .image))
        #expect(image.tokens == TokenEstimator.imageTokens(width: 560, height: 280))
        #expect(image.tokens == 200, "20 patches across by 10 down")
        #expect(image.label == "Read")
    }

    /// A header Herdway cannot read gets the stated fallback, and the record counts how many times that
    /// happened rather than blending the guess in silently.
    @Test func anImageWithNoReadableSizeUsesTheStatedFallback() throws {
        let truncated = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]).base64EncodedString()
        let (t, record) = try built([
            try assistant("r1", ctx: 1_000, output: 100, toolUse: [call("t1", "Read", ["file_path": "/tmp/p/shot.png"])]),
            try imageResult("t1", base64: truncated),
            try assistant("r2", ctx: 3_000, output: 10),
        ])
        #expect(firstPart(t, 2, .image)?.tokens == TokenEstimator.imageTokensWhenUnknown)
        #expect(firstPart(t, 2, .image)?.tokens == 1_763)
        #expect(record.imagesWithoutDimensions == 1)
    }

    // MARK: 10–13 · What arrived from outside the model

    @Test func theUsersPromptIsCounted() throws {
        let prompt = "Read the plan and tell me which of the three options is cheapest to build."
        let expected = TokenEstimator.estimate(prompt, kind: .prose)
        let (t, record) = try built([
            try assistant("r1", ctx: 1_000, output: 100),
            try userText(prompt),
            try assistant("r2", ctx: 1_100 + expected, output: 10),
        ])
        #expect(firstPart(t, 2, .prompt)?.tokens == expected)
        #expect(point(t, 2)?.unattributed == 0)
        #expect(record.userMessages == 1, "a real turn still counts as one")
    }

    /// The regression that carries the measurement. A skill launch writes its whole body as one `isMeta` user
    /// record — 922,977 characters in record 74 of `962b7998-…` on this Mac, whose surrounding pair grew
    /// 349,843 tokens against the 347 that were attributed while it was dropped. Over the 321 top-level
    /// sessions here, counting these is worth 1,774,915 tokens and moves the corpus from 82.6 % to 85.0 %
    /// within ±10 % of the vendor's counter.
    ///
    /// The record still is not one of the user's turns, and the early return that keeps it out of
    /// `userMessages` and `firstPrompt` is exactly what this asserts alongside it.
    @Test func aSkillBodyInjectedAsAMetaRecordIsCounted() throws {
        let body = String(repeating: "skill body line\n", count: 25_000)   // 400,000 characters
        #expect(body.count == 400_000)
        let expected = TokenEstimator.estimate(body, kind: .prose)
        let (t, record) = try built([
            try assistant("r1", ctx: 1_000, output: 100),
            try userText(body, isMeta: true),
            try assistant("r2", ctx: 1_100 + expected, output: 10),
        ])
        let injected = try #require(firstPart(t, 2, .injected))
        #expect(injected.tokens == expected)
        #expect(injected.tokens > 90_000, "400,000 characters is not a rounding difference")
        #expect(point(t, 2)?.unattributed == 0)
        #expect(record.userMessages == 0, "an injected body is not one of the user's turns")
        #expect(record.firstPrompt.isEmpty)
    }

    /// The same, for the other early return: user text that opens with a tag. The band is labelled with the
    /// tag so the hover can name what arrived.
    @Test func aTagPrefixedUserRecordIsCounted() throws {
        let body = "<system-reminder>\n" + String(repeating: "remember this. ", count: 2_000) + "\n</system-reminder>"
        let expected = TokenEstimator.estimate(body, kind: .prose)
        let (t, record) = try built([
            try assistant("r1", ctx: 1_000, output: 100),
            try userText(body),
            try assistant("r2", ctx: 1_100 + expected, output: 10),
        ])
        let injected = try #require(firstPart(t, 2, .injected))
        #expect(injected.tokens == expected)
        #expect(injected.label == "system-reminder")
        #expect(point(t, 2)?.unattributed == 0)
        #expect(record.userMessages == 0)
    }

    /// `attachment` records carry 4,361,492 tokens across this Mac's top-level transcripts, `edited_text_file`
    /// the largest of them at 1,991,486.
    @Test func anAttachmentIsCounted() throws {
        let snippet = String(repeating: "let value = compute()\n", count: 429)   // 9,438 characters
        let expected = TokenEstimator.estimate(snippet, kind: .prose)
        let (t, _) = try built([
            try assistant("r1", ctx: 1_000, output: 100),
            try attachment(type: "edited_text_file", snippet: snippet),
            try assistant("r2", ctx: 1_100 + expected, output: 10),
        ])
        let injected = try #require(firstPart(t, 2, .injected))
        #expect(injected.tokens == expected)
        #expect(injected.label == "edited_text_file")
        #expect(point(t, 2)?.unattributed == 0)
    }

    @Test func deferredToolNamesStayUnpricedWithoutProofOfLoading() throws {
        let initial = try line(["type": "attachment", "attachment": ["type": "deferred_tools_delta",
                                                                   "surfacedNames": ["before-first"]]])
        let discovered = try line(["type": "attachment", "attachment": ["type": "deferred_tools_delta",
                                                                      "surfacedNames": ["tool-a", "tool-b"]]])
        let after = try line(["type": "attachment", "attachment": ["type": "deferred_tools_delta",
                                                                 "surfacedNames": ["after-last"]]])
        let (t, _) = try built([
            initial,
            try assistant("r1", ctx: 1_000, output: 100),
            discovered,
            try assistant("r2", ctx: 1_800, output: 10),
            after,
        ])
        #expect(t.deferredToolNameMentions == 2, "only names recorded between measured requests belong to a gap")
        #expect(point(t, 1)?.surfacedToolNames.isEmpty == true)
        #expect(point(t, 2)?.surfacedToolNames == ["tool-a", "tool-b"])
        #expect(t.measuredGrowth == 800)
        #expect(t.attributedGrowth == 100, "a recorded name does not prove a definition entered context")
        #expect(point(t, 2)?.unattributed == 700)
        let columns = TimelineColumns.build(t)
        let readout = TimelineReadout.build(columns[1], previous: columns[0])
        #expect(readout.residual == "700 unattributed · 2 tool names recorded")
        #expect(readout.residualHelp?.contains("tool-a, tool-b") == true)
        #expect(readout.residualHelp?.contains("does not say whether their definitions entered context") == true)
        #expect(readout.residualHelp?.contains("before-first") == false)
        #expect(readout.residualHelp?.contains("after-last") == false)

        let (accounted, _) = try built([
            try assistant("r1", ctx: 1_000, output: 100),
            discovered,
            try assistant("r2", ctx: 1_100, output: 10),
        ])
        #expect(accounted.deferredToolNameMentions == 0, "a delta with no unexplained growth needs no warning")
        #expect(point(accounted, 2)?.surfacedToolNames.isEmpty == true)
    }

    /// Two attachments are in front of the model for one request and replaced by the next one's copy, so
    /// neither is part of the growth between two requests: over this Mac's pairs whose only other input was a
    /// result under 20 characters, a gap with a `total_tokens_reminder` grew a median 2 tokens beyond the
    /// result's framing, and one with a `batching_reminder_sent` 2. Counted, they were 0.7 % of the measured
    /// growth, in bands that named a cause for tokens that never arrived.
    @Test func aTransientReminderIsNotPartOfTheGrowth() throws {
        let (t, _) = try built([
            try assistant("r1", ctx: 1_000, output: 100),
            try line(["parentUuid": "u1", "type": "attachment", "uuid": "u2",
                      "attachment": ["type": "total_tokens_reminder", "text": "<total_tokens>14965161 tokens left</total_tokens>"],
                      "rendered": [["content": "<system-reminder>\n<total_tokens>14965161 tokens left</total_tokens>\n</system-reminder>"]]]),
            try line(["parentUuid": "u2", "type": "attachment", "uuid": "u3",
                      "attachment": ["type": "batching_reminder_sent",
                                     "text": "First privately list what you need next; then request every item that doesn't depend on another's result in this one response."]]),
            try assistant("r2", ctx: 1_100, output: 10),
        ])
        #expect(tokens(t, 2, .injected) == 0)
        #expect(point(t, 2)?.unattributed == 0)
        #expect(t.agreement == 1)
    }

    /// From 2.1.272 Claude Code records the text the model received beside the attachment, under `rendered`.
    /// For `environment`, `session_context` and `bash_output_audience_note` that is the only place the content
    /// is — an `environment` record measured 96 tokens of growth that the attachment's own fields put at none —
    /// and where both exist it is the rendered text, not the raw snippet, that the model read.
    @Test func anAttachmentsRenderedTextIsWhatIsCounted() throws {
        let environment = "<system-reminder>\n# Environment\nYou have been invoked in the following environment: \n - Primary working directory: /tmp/p\n - Platform: darwin\n</system-reminder>"
        let snippet = String(repeating: "let value = compute()\n", count: 40)
        let note = "<system-reminder>\nNote: /tmp/p/a.swift changed on disk since you last read it.\n" + snippet + "</system-reminder>"
        let expected = TokenEstimator.estimate(environment, kind: .prose) + TokenEstimator.estimate(note, kind: .prose)
        let (t, _) = try built([
            try assistant("r1", ctx: 1_000, output: 100),
            try line(["parentUuid": "u1", "type": "attachment", "uuid": "u2", "attachment": ["type": "environment"],
                      "rendered": [["content": environment]]]),
            try line(["parentUuid": "u2", "type": "attachment", "uuid": "u3",
                      "attachment": ["type": "edited_text_file", "filename": "/tmp/p/a.swift", "snippet": snippet],
                      "rendered": [["content": note]]]),
            try assistant("r2", ctx: 1_100 + expected, output: 10),
        ])
        let injected = (point(t, 2)?.parts ?? []).filter { $0.kind == .injected }
        #expect(Set(injected.map(\.label)) == ["environment", "edited_text_file"])
        #expect(injected.first { $0.label == "environment" }?.tokens == TokenEstimator.estimate(environment, kind: .prose))
        #expect(injected.first { $0.label == "edited_text_file" }?.tokens == TokenEstimator.estimate(note, kind: .prose))
        #expect(point(t, 2)?.unattributed == 0)
    }

    // MARK: 14–15 · The residual

    @Test func aPositiveResidualIsDrawnAsUnattributed() throws {
        let (t, _) = try built([
            try assistant("r1", ctx: 1_000, output: 7_000, text: String(repeating: "a", count: 100)),
            try assistant("r2", ctx: 11_000, output: 10),
        ])
        #expect(point(t, 2)?.unattributed == 3_000)
        #expect(firstPart(t, 2, .unattributed)?.tokens == 3_000)
        #expect(t.measuredGrowth == 10_000)
        #expect(t.attributedGrowth == 7_000, "the residual is not counted as something Herdway named")
    }

    /// There is no honest stacked representation of a negative residual. 30 of this Mac's 321 sessions
    /// over-attribute by more than 10 %, and those are Bash sessions whose large results run nearer 2.5
    /// characters per token than the flat ratio charges — the calibration's own ±15 %, not a missing part.
    @Test func aNegativeResidualIsNotDrawnAsABand() throws {
        let (t, _) = try built([
            try assistant("r1", ctx: 1_000, output: 7_000, text: String(repeating: "a", count: 100)),
            try assistant("r2", ctx: 6_000, output: 10),
        ])
        #expect(point(t, 2)?.unattributed == -2_000)
        #expect(firstPart(t, 2, .unattributed) == nil)
        #expect((point(t, 2)?.parts ?? []).allSatisfy { $0.tokens >= 0 })
        #expect(t.gaps.isEmpty, "a positive growth that was over-attributed is not a gap")
    }

    // MARK: 16–18 · The gaps

    /// This Mac's own auto compaction: 1,000,022 tokens in, 17,915 kept, 982,107 dropped.
    @Test func aCompactionIsAGapNotABar() throws {
        let (t, _) = try built([
            try assistant("r1", ctx: 1_000_022, output: 500),
            try compactBoundary(trigger: "auto", pre: 1_000_022, post: 17_915, dropped: 982_107),
            try assistant("r2", ctx: 17_915, output: 10),
        ])
        #expect(t.gaps.count == 1)
        let gap = try #require(t.gaps.first)
        #expect(gap.beforeIndex == 2)
        #expect(gap.from == 1_000_022)
        #expect(gap.to == 17_915)
        #expect(gap.cause == .compaction(trigger: "auto", preTokens: 1_000_022, postTokens: 17_915, droppedTokens: 982_107))
        #expect(point(t, 2)?.isBaseline == true)
        #expect(t.measuredGrowth == 0, "a dropped prefix is not growth Herdway failed to attribute")
        #expect(t.attributedGrowth == 0)
    }

    /// Seven of this Mac's thirteen Claude context drops carry a `<command-name>` and no compaction record.
    /// `/model` and `/effort` rebuild the cached prefix; the gap is named, and it is not called a compaction.
    @Test func aModelSwitchIsAGapButNotACompaction() throws {
        let (t, _) = try built([
            try assistant("r1", ctx: 500_000, output: 500),
            try userText("<command-name>/model</command-name>\n<command-message>model</command-message>"),
            try assistant("r2", ctx: 30_000, output: 10),
        ])
        #expect(t.gaps.count == 1)
        #expect(t.gaps.first?.cause == .command("model"))
        #expect(point(t, 2)?.isBaseline == true)
    }

    /// Four of the thirteen carry nothing identifiable. The gap is named, never explained.
    @Test func anUnexplainedDropIsNamedNotExplained() throws {
        let (t, _) = try built([
            try assistant("r1", ctx: 400_000, output: 500),
            try assistant("r2", ctx: 120_000, output: 10),
        ])
        #expect(t.gaps.count == 1)
        #expect(t.gaps.first?.cause == .unexplained)
        #expect(t.measuredGrowth == 0)
    }

    // MARK: 19–20 · Codex

    private func tokenCount(input: Int?, total: Int?, window: Int? = nil, nullInfo: Bool = false) throws -> String {
        var payload: [String: Any] = ["type": "token_count"]
        if nullInfo {
            payload["info"] = NSNull()
        } else {
            var usage: [String: Any] = [:]
            if let input { usage["input_tokens"] = input }
            if let total { usage["total_tokens"] = total }
            var info: [String: Any] = ["last_token_usage": usage]
            if let window { info["model_context_window"] = window }
            payload["info"] = info
        }
        return try line(["timestamp": "2026-09-08T10:00:00.000Z", "type": "event_msg", "payload": payload])
    }

    /// A rollout above the size cap draws what its tail holds and says that is what it did. 1,243 of this
    /// Mac's 1,626 Codex records are already tail-only for the same reason.
    @Test func aTailOnlyTranscriptDrawsWhatItHasAndSaysSo() throws {
        let url = try write([
            try tokenCount(input: 1_000, total: 1_200, window: 272_000),
            try tokenCount(input: 5_000, total: 5_400),
        ])
        let t = RequestTimeline.buildCodex(rollout: url, record: codexRecord(url), fullScanBytes: 64)
        #expect(FS.fileSize(url) > 64)
        #expect(t.isComplete == false)
        #expect(t.truncationReason != nil)
        #expect(t.points.count > 0)
    }

    @Test func aRefusedRolloutReadDoesNotClaimACompleteTimeline() {
        let directory = TestSandbox.tempDirectory("timeline-refused-rollout")
        let t = RequestTimeline.buildCodex(rollout: directory, record: codexRecord(directory))
        #expect(!t.isComplete)
        #expect(t.truncationReason?.contains("stopped before its end") == true)
        #expect(t.points.isEmpty)

        // A refused bounded tail must not fall back to streaming a potentially huge rollout in full.
        let bounded = RequestTimeline.buildCodex(rollout: directory, record: codexRecord(directory), fullScanBytes: -1)
        #expect(!bounded.isComplete)
        #expect(bounded.truncationReason == "rollout tail could not be read")
        #expect(bounded.points.isEmpty)
    }

    /// Codex writes one cumulative counter per turn and nothing that says what moved it, so a thread has
    /// heights and no split. A rate-limit refresh carries `info: null` and is not a turn; a counter zeroed in
    /// every component but `total_tokens` is the history Codex kept after a compaction.
    @Test func aCodexThreadDrawsItsTurnsFromTheCounter() throws {
        let url = try write([
            try tokenCount(input: 1_000, total: 1_200, window: 272_000),
            try tokenCount(input: 5_000, total: 5_400),
            try tokenCount(input: nil, total: nil, nullInfo: true),
            try tokenCount(input: 0, total: 900),
        ])
        let t = RequestTimeline.buildCodex(rollout: url, record: codexRecord(url))
        #expect(t.hasParts == false)
        #expect(t.isComplete)
        #expect(t.points.map(\.context) == [1_000, 5_000, 900], "the null-info event is not a turn")
        #expect(t.contextWindow == 272_000)
        #expect(t.gaps.count == 1)
        #expect(t.gaps.first?.cause == .compaction(trigger: "codex", preTokens: 5_000, postTokens: 900, droppedTokens: 4_100))
        #expect(t.points.last?.isBaseline == true)
        #expect(t.agreement == nil, "there is no split here to agree with the counter")
    }

    // MARK: 21–22 · The aggregates

    /// The acceptance, expressed as a test rather than a claim: over a session built from every part above,
    /// the split sums to the measured growth within ±10 %.
    @Test func theSplitSumsToTheGrowthOnASyntheticSession() throws {
        let output = 2_000, thinking = 500, resultChars = 8_000
        let text = String(repeating: "a", count: 400)
        let input: [String: Any] = ["command": String(repeating: "x", count: 86)]
        let prompt = "keep going, and check the other two call sites as well"
        let injected = String(repeating: "reminder line\n", count: 500)
        let snippet = String(repeating: "let value = compute()\n", count: 200)

        let resultTokens = Self.pinned.tokens(chars: resultChars, results: 1, tool: "Bash")
        let promptTokens = TokenEstimator.estimate(prompt, kind: .prose)
        let injectedTokens = TokenEstimator.estimate(injected, kind: .prose)
        let snippetTokens = TokenEstimator.estimate(snippet, kind: .prose)

        var records: [String] = []
        var context = 30_000
        var totalAttributed = 0
        // One pair carries 3,000 tokens Herdway cannot name, which is what the `unattributed` band is for.
        let unnamedPair = 6
        for i in 1...12 {
            records.append(try assistant("r\(i)", ctx: context, output: output, thinking: thinking, text: text,
                                         toolUse: [call("t\(i)", "Bash", input)], effort: "max"))
            guard i < 12 else { break }
            var attributed = output + resultTokens
            records.append(try toolResult("t\(i)", text: String(repeating: "x", count: resultChars)))
            if i % 3 == 0 { records.append(try userText(prompt)); attributed += promptTokens }
            if i % 4 == 0 { records.append(try userText(injected, isMeta: true)); attributed += injectedTokens }
            if i % 5 == 0 { records.append(try attachment(type: "edited_text_file", snippet: snippet)); attributed += snippetTokens }
            totalAttributed += attributed
            context += attributed + (i == unnamedPair ? 3_000 : 0)
        }

        let (t, _) = try built(records)
        #expect(t.points.count == 12)
        #expect(t.gaps.isEmpty)
        #expect(t.attributedGrowth == totalAttributed)
        #expect(t.measuredGrowth == totalAttributed + 3_000)
        let agreement = try #require(t.agreement)
        #expect(abs(agreement - 1) <= 0.10, "agreement was \(agreement)")
        #expect(firstPart(t, unnamedPair + 1, .unattributed)?.tokens == 3_000)
        #expect(point(t, 2)?.effort == "max", "the level the request ran at rides on the point")
    }

    /// The Doctor finding this index exists for: it names the files and offers nothing but opening them.
    /// Herdway does not call a re-read waste, so no fix may edit, delete or rewrite anything.
    @Test func theRereadFindingNamesTheFilesAndOffersOnlyOpen() async throws {
        let plan = "/tmp/p/docs/14-optimization-plan.md"
        let master = "/tmp/p/docs/00-MASTER-PLAN.md"
        func session(_ id: String) -> SessionRecord {
            var r = SessionRecord(agent: .claude, sessionId: id, projectPath: "/tmp/p", title: id, firstPrompt: "",
                                  startedAt: Date(), endedAt: Date(), models: ["claude-opus-5"], usage: TokenUsage(),
                                  costEstimate: nil, turns: 4, userMessages: 2, toolCalls: ["Read": 4], toolResultChars: ["Read": 270_000],
                                  skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: 30_000,
                                  lastContextTokens: 300_000, contextWindow: 1_000_000, transcriptPath: "/tmp/p/\(id).jsonl",
                                  transcriptBytes: 1_000, cliVersion: "2.1.257", gitBranch: nil, isSubagent: false,
                                  source: nil, resumeCommand: nil)
            r.fileReads = [plan: FileReadTally(reads: 2, chars: 150_000),
                           master: FileReadTally(reads: 2, chars: 120_000)]
            return r
        }
        var index = SessionIndex()
        index.sessions = [session("s1"), session("s2")]
        index.toolCalibration = Self.pinned
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: index, forecasts: [:],
                                                     bench: [:], disk: DiskReport())
        let reread = findings.filter { $0.id == "context.reread" }
        #expect(reread.count == 1, "one finding, not one per file")
        let f = try #require(reread.first)
        #expect(f.severity == .info)
        #expect(f.evidence.contains { $0.contains("14-optimization-plan.md") })
        #expect(f.evidence.contains { $0.contains("00-MASTER-PLAN.md") })
        for fix in f.fixes {
            switch fix.kind {
            case .openInEditor, .reveal: continue
            default: Issue.record("the re-read finding offered \(fix.kind), which changes something")
            }
        }
        #expect(f.fixes.allSatisfy { !$0.destructive })
    }

    // MARK: 23–27 · Tool definitions a ToolSearch result loaded (Q36)

    /// `pinned` with two sized definitions, at this Mac's medians: Monitor over 85 clean loads, TaskStop over 18.
    static let withDefinitions: ToolTokenCalibration = {
        var c = pinned
        c.definitionTokens = ["Monitor": 2_938, "TaskStop": 351]
        c.definitionLoads = ["Monitor": 85, "TaskStop": 18]
        return c
    }()

    /// What a ToolSearch call returns: `tool_reference` blocks and no text, which the API expands into the
    /// named tools' definitions.
    private func referenceResult(_ id: String, _ names: [String]) throws -> String {
        let block: [String: Any] = ["type": "tool_result", "tool_use_id": id,
                                    "content": names.map { ["type": "tool_reference", "tool_name": $0] }]
        return try line(["type": "user", "sessionId": "s1", "timestamp": "2026-09-08T10:00:01.000Z",
                         "message": ["role": "user", "content": [block]]])
    }

    /// Before this, a load was charged nothing and every Monitor load left a 2,937-token step unexplained — the
    /// median residual of the 185 request pairs on this Mac that held one.
    @Test func aToolSearchLoadIsChargedItsCalibratedDefinition() throws {
        let (t, _) = try built([
            try assistant("r1", ctx: 30_000, output: 100, toolUse: [call("t1", "ToolSearch", ["query": "select:Monitor"])]),
            try referenceResult("t1", ["Monitor"]),
            try assistant("r2", ctx: 33_038, output: 10),
        ], calibration: Self.withDefinitions)
        let part = try #require(firstPart(t, 2, .toolDefinitions))
        #expect(part.tokens == 2_938)
        #expect(part.label == "Monitor definition (calibrated)")
        #expect(tokens(t, 2, .toolResult) == 0, "a load has no text; its framing is inside the measured cost")
        #expect(point(t, 2)?.unattributed == 0)
        #expect(point(t, 2)?.unsizedDefinitionNames.isEmpty == true)
        // Calibrated, and said so wherever the band is named: the legend and the readout's largest contributor.
        #expect(RequestPart.Kind.toolDefinitions.label == "tool definitions (calibrated)")
        #expect(TimelineColumns.legendKinds(t).contains(.toolDefinitions))
        let columns = TimelineColumns.build(t)
        #expect(TimelineReadout.build(columns[1], previous: columns[0]).largest == "Monitor definition (calibrated) 2.9K")
    }

    /// Matched counters and fixed prior calibration across three held-out transcripts. Only the
    /// exposure evidence changes. A tool's candidate name by itself cannot buy agreement.
    @Test func matchedExposureControlsPreserveTheUnexplainedCounterGrowth() throws {
        let name = "FixtureLookup"
        var calibration = Self.pinned
        let prior = ToolTokenCalibration.definitionCosts(from: [name: [504, 508, 512, 516, 520]])
        calibration.definitionTokens = prior.tokens
        calibration.definitionLoads = prior.loads
        let end = try assistant("next", ctx: 1_800, output: 10, text: "done", version: "2.1.280")
        let start = try assistant("start", ctx: 1_000, output: 120, text: "ok", version: "2.1.280")
        let search = try assistant("start", ctx: 1_000, output: 120,
                                   toolUse: [call("lookup", "ToolSearch")], version: "2.1.280")
        let delta = try line(["type": "attachment", "uuid": "delta",
                              "attachment": ["type": "deferred_tools_delta", "surfacedNames": [name]]])
        let record = try line(["type": "attachment", "attachment": ["type": "deferred_tools_record",
                               "nameOnlyAnnouncements": ["delta"], "entries": []]])
        for (rows, definitionTokens, kind) in [
            ([search, try referenceResult("lookup", [name]), end], 512, Q36Pairs.Evidence.exposed),
            ([start, delta, end, record], 0, .nameOnly),
            ([start, end], 0, .noRecordedTool),
        ] {
            let transcript = try write(rows)
            let session = try #require(ClaudeTranscripts.parse(transcript))
            let collector = TimelineCollector(calibration: calibration)
            let t = RequestTimeline.build(transcript: transcript, record: session, collector: collector)
            var probe = Q36Pairs()
            probe.observe(t, collector: collector, record: session)
            #expect(probe.totals.count == 1)
            #expect(probe.totals[kind]?.pairs == 1)
            #expect(t.measuredGrowth == 800)
            #expect(t.attributedGrowth == 120 + definitionTokens)
            #expect(tokens(t, 2, .toolDefinitions) == definitionTokens)
            let residual = 680 - definitionTokens
            #expect(tokens(t, 2, .unattributed) == residual)
            #expect(TimelinePaneCopy.attributionSummary(t)?.contains("\(residual) unattributed") == true)
            #expect(TimelinePaneCopy.deferredToolNote(t) == nil)
        }
    }

    /// A result pays its framing once however many tools it names. Over the 10 multi-tool loads on this Mac
    /// whose every name was sized, this rule landed within −2.0 % to +2.2 % of what the counter measured.
    @Test func aLoadOfSeveralToolsPaysItsFramingOnce() throws {
        let expected = 2_938 + 351 - ToolTokenCalibration.framingTokensPerResult
        let (t, _) = try built([
            try assistant("r1", ctx: 30_000, output: 100, toolUse: [call("t1", "ToolSearch")]),
            try referenceResult("t1", ["Monitor", "TaskStop"]),
            try assistant("r2", ctx: 30_100 + expected, output: 10),
        ], calibration: Self.withDefinitions)
        #expect(tokens(t, 2, .toolDefinitions) == expected)
        #expect(firstPart(t, 2, .toolDefinitions)?.label == "Monitor, TaskStop definitions (calibrated)")
        #expect(point(t, 2)?.unattributed == 0)
    }

    /// A tool with too few measured loads is named beside the growth it leaves, never priced by guess. Here
    /// WebSearch, which this Mac loaded 28 times and only ever together with WebFetch.
    @Test func anUnsizedDefinitionIsNamedNotGuessed() throws {
        let (t, _) = try built([
            try assistant("r1", ctx: 30_000, output: 100, toolUse: [call("t1", "ToolSearch")]),
            try referenceResult("t1", ["Monitor", "WebSearch"]),
            try assistant("r2", ctx: 33_378, output: 10),
        ], calibration: Self.withDefinitions)
        #expect(tokens(t, 2, .toolDefinitions) == 2_938)
        #expect(point(t, 2)?.unattributed == 340)
        #expect(point(t, 2)?.unsizedDefinitionNames == ["WebSearch"])
        let columns = TimelineColumns.build(t)
        let readout = TimelineReadout.build(columns[1], previous: columns[0])
        #expect(readout.residual == "340 unattributed · 1 definition not sized")
        #expect(readout.residualHelp?.contains("WebSearch") == true)
        #expect(readout.residualHelp?.contains("at least \(ToolTokenCalibration.minimumDefinitionLoads) loads") == true)

        // With nothing calibrated the whole load stays unattributed, and the name is still given.
        let (bare, _) = try built([
            try assistant("r1", ctx: 30_000, output: 100, toolUse: [call("t1", "ToolSearch")]),
            try referenceResult("t1", ["Monitor"]),
            try assistant("r2", ctx: 33_038, output: 10),
        ])
        #expect(tokens(bare, 2, .toolDefinitions) == 0)
        #expect(point(bare, 2)?.unattributed == 2_938)
        #expect(point(bare, 2)?.unsizedDefinitionNames == ["Monitor"])
    }

    /// Claude Code records what became of a delta's surfaced names in a later `deferred_tools_record`. A delta
    /// it marks as a name-only announcement went out without its definitions — the 2.1.280 request builder
    /// renders it with no surfaced names and adds no `tool_addition` — so those names are no candidate for the
    /// gap. One whose names the record lists among the definitions it sent did load them, which is stated as
    /// such. A delta it says nothing about keeps the old sentence. The 139 marked deltas in this Mac's measured
    /// gaps with no ToolSearch load beside them left a median 217 tokens unexplained with no skill launch in
    /// the gap and 824 with one: the text around them, not the names.
    @Test func whatClaudeCodeRecordedAboutADeltaDecidesHowItsNamesAreShown() throws {
        func delta(_ uuid: String, _ names: [String]) throws -> String {
            try line(["parentUuid": "p", "type": "attachment", "uuid": uuid,
                      "attachment": ["type": "deferred_tools_delta", "addedNames": names, "surfacedNames": names]])
        }
        func record(_ uuid: String, entries: [String] = [], nameOnly: [String] = []) throws -> String {
            try line(["parentUuid": "p", "type": "attachment", "uuid": uuid,
                      "attachment": ["type": "deferred_tools_record", "entries": entries.map { ["name": $0] },
                                     "nameOnlyAnnouncements": nameOnly]])
        }
        let (t, _) = try built([
            try assistant("r1", ctx: 1_000, output: 100),
            try delta("delta-1", ["mcp__docs__batch"]),
            try assistant("r2", ctx: 1_320, output: 10),
            try record("rec-1", nameOnly: ["delta-1"]),
            try delta("delta-2", ["mcp__docs__guide"]),
            try assistant("r3", ctx: 1_650, output: 10),
            try delta("delta-3", ["mcp__docs__update"]),
            try assistant("r4", ctx: 2_500, output: 10),
            try record("rec-2", entries: ["mcp__docs__update"]),
        ])
        #expect(point(t, 2)?.unattributed == 220)
        #expect(point(t, 2)?.surfacedToolNames.isEmpty == true, "Claude Code recorded delta-1 as name-only")
        #expect(point(t, 2)?.unsizedDefinitionNames.isEmpty == true)
        #expect(point(t, 3)?.surfacedToolNames == ["mcp__docs__guide"], "Claude Code recorded nothing about delta-2")
        #expect(point(t, 4)?.surfacedToolNames.isEmpty == true)
        #expect(point(t, 4)?.unsizedDefinitionNames == ["mcp__docs__update"], "a later record lists it as sent")
        #expect(t.deferredToolNameMentions == 1)
        let columns = TimelineColumns.build(t)
        #expect(TimelineReadout.build(columns[1], previous: columns[0]).residual == "220 unattributed")
        let sent = TimelineReadout.build(columns[3], previous: columns[2])
        #expect(sent.residual == "840 unattributed · 1 definition not sized")
        #expect(sent.residualHelp?.contains("mcp__docs__update entered context") == true)
    }
}
