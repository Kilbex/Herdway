import Testing
import Foundation
@testable import Herdway

// MARK: - T2 · tool output by content, images by pixels

@Suite(.sandboxedWrites)
struct ImageTokenTests {
    /// Fixtures from 915 measured context deltas in this Mac's transcripts: turns whose only new input was one
    /// image. `delta − ⌈w/28⌉ × ⌈h/28⌉` is a constant (the tool_result envelope) on 52 % of them, exactly.
    @Test func patchGridMatchesTheMeasuredDeltas() {
        #expect(TokenEstimator.imageTokens(width: 1944, height: 1678) == 4200)   // measured delta 4243 = 4200 + 43
        #expect(TokenEstimator.imageTokens(width: 1536, height: 1076) == 2145)   // measured 2188 = 2145 + 43
        #expect(TokenEstimator.imageTokens(width: 1024, height: 1024) == 1369)   // measured 1388 = 1369 + 19
        #expect(TokenEstimator.imageTokens(width: 256, height: 256) == 100)      // measured  119 =  100 + 19
    }

    /// 610 of the 915 samples billed above 1,600 tokens, so a cap there would understate every screenshot.
    /// The only ceiling is geometric: Claude Code downscales the long edge to 2,000 px before sending.
    @Test func thereIsNoPerImageCap() {
        #expect(TokenEstimator.imageTokens(width: 2000, height: 2000) == 5184)
        #expect(TokenEstimator.imageTokens(width: 1600, height: 1200) > 1600)
    }

    /// A 10,672 × 4,000 screenshot is sent as 2,000 × 750. Charging the original overstates it 28-fold.
    @Test func theSizeThatCountsIsTheSizeThatWasSent() {
        let sent = TokenEstimator.imageTokens(width: 2000, height: 750)
        let onDisk = TokenEstimator.imageTokens(width: 10672, height: 4000)
        #expect(sent == 1944)
        #expect(onDisk > sent * 20)
    }

    @Test func zeroOrNegativeDimensionsFallBackRatherThanReturningZero() {
        #expect(TokenEstimator.imageTokens(width: 0, height: 100) == TokenEstimator.imageTokensWhenUnknown)
        #expect(TokenEstimator.imageTokens(width: -1, height: -1) == TokenEstimator.imageTokensWhenUnknown)
    }

    @Test func pngDimensionsComeFromTheIHDRChunk() throws {
        // 8-byte signature, then a 13-byte IHDR chunk: length, "IHDR", width, height, and the rest.
        var d = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        d.append(contentsOf: [0, 0, 0, 13])
        d.append(contentsOf: Array("IHDR".utf8))
        d.append(contentsOf: [0x00, 0x00, 0x03, 0x20])   // 800
        d.append(contentsOf: [0x00, 0x00, 0x02, 0x58])   // 600
        d.append(contentsOf: [8, 6, 0, 0, 0])
        let size = try #require(TokenEstimator.imageDimensions(header: d))
        #expect(size.width == 800 && size.height == 600)
    }

    @Test func jpegDimensionsComeFromTheFrameHeaderPastAnAppSegment() throws {
        var d = Data([0xFF, 0xD8])
        // APP0 with a 16-byte payload, which the walk must step over rather than read.
        d.append(contentsOf: [0xFF, 0xE0, 0x00, 0x10])
        d.append(contentsOf: [UInt8](repeating: 0, count: 14))
        // SOF0: length, precision, height, width, components.
        d.append(contentsOf: [0xFF, 0xC0, 0x00, 0x11, 0x08])
        d.append(contentsOf: [0x02, 0xEE])   // height 750
        d.append(contentsOf: [0x07, 0xD0])   // width 2000
        d.append(contentsOf: [UInt8](repeating: 0, count: 16))
        let size = try #require(TokenEstimator.imageDimensions(header: d))
        #expect(size.width == 2000 && size.height == 750)
        #expect(TokenEstimator.imageTokens(width: size.width, height: size.height) == 1944)
    }

    /// The image is read from its own base64, because a sub-agent transcript writes no `toolUseResult` at all —
    /// 852 of this Mac's 1,968 image results, and every one of them decodes from its bytes.
    @Test func dimensionsDecodeFromBase64() throws {
        var d = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        d.append(contentsOf: [0, 0, 0, 13])
        d.append(contentsOf: Array("IHDR".utf8))
        d.append(contentsOf: [0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x80, 8, 6, 0, 0, 0])
        let size = try #require(TokenEstimator.imageDimensions(base64: d.base64EncodedString()))
        #expect(size.width == 256 && size.height == 128)
    }

    @Test func unknownFormatsReturnNilRatherThanAGuess() {
        #expect(TokenEstimator.imageDimensions(header: Data(repeating: 0x41, count: 64)) == nil)
        #expect(TokenEstimator.imageDimensions(base64: "not base64 at all !!!") == nil)
    }

    /// A signature can match while the size fields are zero. Returning (0, 0) would charge the flat fallback
    /// without the UI counting the image as one it could not measure.
    @Test func aZeroSizedHeaderIsAFailureNotASize() {
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        png.append(contentsOf: [0, 0, 0, 13])
        png.append(contentsOf: Array("IHDR".utf8))
        png.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0, 8, 6, 0, 0, 0])
        #expect(TokenEstimator.imageDimensions(header: png) == nil)
        var gif = Data(Array("GIF89a".utf8))
        gif.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        #expect(TokenEstimator.imageDimensions(header: gif) == nil)
    }
}

// MARK: - T4 · hook time from all families, and T5 · severity by controllable share

@Suite(.sandboxedWrites)
struct HookLatencyFixtureTests {
    private func entry(api: Double, tool: Double = 0, wall: Double = 0, metrics: [String: Any]? = nil) -> [String: Any] {
        var e: [String: Any] = ["lastAPIDuration": api, "lastToolDuration": tool, "lastDuration": wall]
        if let metrics { e["lastSessionMetrics"] = metrics }
        return e
    }

    /// 10.5 s of hooks with no recorded API time at all. Requiring `lastAPIDuration > 0` meant
    /// a hook-heavy project without API timing had no card, and nothing in the suite noticed.
    @Test func aProjectWithNoApiTimeButRealHooksStillGetsABreakdown() throws {
        let out = AppModel.latencyBreakdowns(inventory: Inventory(), bench: [:], projectEntries: [
            "/hooks-only": entry(api: 0, wall: 6_536, metrics: ["hook_duration_ms_count": 405, "hook_duration_ms_avg": 26.041975,
                                                                "hook_duration_ms_p95": 59.8, "hook_duration_ms_max": 872,
                                                                "pre_tool_hook_duration_ms_count": 403, "pre_tool_hook_duration_ms_avg": 0.109181]),
        ])
        let b = try #require(out["/hooks-only"])
        #expect(Int(b.hookMs.rounded()) == 10_547)
        #expect(b.hookCount == 405)
        #expect(b.hookSource == "all hook events")
        #expect(Int(b.preToolHookMs.rounded()) == 44)   // the pre-tool family is shown, not charged
    }

    /// The pre-tool family is the fallback, never a subset: charging it when the all-hooks family exists
    /// reported 10.5 s of hooks as 0.04 s.
    @Test func preToolIsUsedOnlyWhenTheAllHooksFamilyIsAbsent() throws {
        let out = AppModel.latencyBreakdowns(inventory: Inventory(), bench: [:], projectEntries: [
            "/only-pretool": entry(api: 1_000, metrics: ["pre_tool_hook_duration_ms_count": 100, "pre_tool_hook_duration_ms_avg": 2]),
        ])
        let b = try #require(out["/only-pretool"])
        #expect(b.hookSource == "pre-tool hooks only")
        #expect(Int(b.hookMs.rounded()) == 200)
    }

    @Test func aProjectWithNothingRecordedGetsNoCard() {
        let out = AppModel.latencyBreakdowns(inventory: Inventory(), bench: [:], projectEntries: [
            "/silent": ["lastAPIDuration": 0.0],
            "/tools-only": ["lastToolDuration": 5_000.0],
        ])
        #expect(out["/silent"] == nil)
        #expect(out["/tools-only"] != nil)
    }
}

@Suite(.sandboxedWrites)
struct ControllableShareTests {
    private func forecast(vendor: Int, yours: [(String, Int, String?)], measured: [Int], project: String) -> ContextForecast {
        var items = [ContextItem(category: .systemPrompt, label: "system prompt", tokens: vendor, bytes: 0, path: nil,
                                 note: "Calibrated from your sessions", isEstimated: true, deferred: false)]
        items += yours.map { ContextItem(category: .instructions, label: $0.0, tokens: $0.1, bytes: 0, path: $0.2, note: nil, isEstimated: true, deferred: false) }
        return ContextForecast(agent: .claude, projectPath: project, items: items, contextWindow: 1_000_000,
                               measuredFirstTurn: measured, culledSkills: [], truncatedSkillDescriptions: [],
                               skillListingChars: 0, skillListingBudgetChars: 0)
    }

    /// Severity has to follow what a person can act on. A high-severity alarm about 40K tokens of which 36K
    /// are the vendor's own system prompt is a false alarm.
    @Test func aHeavyStartupThatIsAlmostAllVendorIsInformational() async throws {
        let f = forecast(vendor: 33_698, yours: [("CLAUDE.md", 4_171, "/p/CLAUDE.md")], measured: [40_831, 40_831], project: "/p")
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: ["/p|claude": f],
                                                     bench: [:], disk: DiskReport())
        let heavy = try #require(findings.first { $0.id == "context.heavy.claude" })
        #expect(heavy.severity == .info)
        #expect(heavy.title.contains("tokens"))
        #expect(heavy.title.hasPrefix("4.2K of the 40.8K"))
    }

    /// …and it has to fire when the controllable share really is large.
    @Test func aHeavyStartupYouOwnIsHighSeverity() async {
        let f = forecast(vendor: 10_000, yours: [("CLAUDE.md", 30_000, "/p/CLAUDE.md")], measured: [40_000], project: "/p")
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: ["/p|claude": f],
                                                     bench: [:], disk: DiskReport())
        #expect(findings.first { $0.id == "context.heavy.claude" }?.severity == .high)
    }

    /// The headline describes one project, so the items it names must come from that project — it used to pool
    /// them across every heavy project and offer an "Open" button for a file contributing nothing to the total.
    @Test func theNamedContributorsBelongToTheProjectInTheHeadline() async {
        let worst = forecast(vendor: 10_000, yours: [("worst.md", 20_000, "/worst/CLAUDE.md")], measured: [40_000], project: "/worst")
        let other = forecast(vendor: 10_000, yours: [("other.md", 19_000, "/other/CLAUDE.md")], measured: [30_000], project: "/other")
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(),
                                                     forecasts: ["/worst|claude": worst, "/other|claude": other],
                                                     bench: [:], disk: DiskReport())
        let heavy = findings.first { $0.id == "context.heavy.claude" }
        #expect(heavy?.paths == ["/worst/CLAUDE.md"])
        #expect(heavy?.detail.contains("/other/CLAUDE.md") == false)
    }
}

@Suite(.sandboxedWrites)
struct BackupHygieneTests {
    /// The finding must name only what the test suite left behind, never a backup of a real config.
    @Test func onlyBackupsOfTestFixturesAreOffered() throws {
        let root = TestSandbox.tempDirectory("backups")
        try FS.$scopedApplicationSupport.withValue(root) {
            let dir = Backups.root
            try "x".write(to: dir.appending(path: "2026-09-05T07-49-43.650Z____var__folders__T__herdway-tests-ABC__settings.json"), atomically: true, encoding: .utf8)
            try "x".write(to: dir.appending(path: "2026-09-05T07-49-43.651Z____Users__me__.claude__settings.json"), atomically: true, encoding: .utf8)
            let strays = Backups.testArtifacts().map { URL(fileURLWithPath: $0.path).lastPathComponent }
            #expect(strays.count == 1)
            #expect(strays.first?.contains("herdway-tests-") == true)
        }
    }
}

@Suite(.sandboxedWrites)
struct TargetedJSONScanTests {
    private func line(_ s: String) -> Data { Data(s.utf8) }

    @Test func extractsATopLevelValueWithoutTouchingTheRest() throws {
        let d = line(#"{"type":"user","message":{"content":[{"a":1}]},"toolUseResult":{"huge":"xxxx"}}"#)
        let m = try #require(JSONL.rawValue(d, topLevelKey: "message"))
        #expect(String(decoding: m, as: UTF8.self) == #"{"content":[{"a":1}]}"#)
        #expect(JSONL.object(m)?["content"] != nil)
    }

    /// The whole point of the scanner: a key name that appears inside a text value is not a key.
    @Test func aKeyNameInsideAStringIsNotAKey() {
        let d = line(#"{"note":"the word \"message\": appears here","message":{"real":true}}"#)
        let m = JSONL.rawValue(d, topLevelKey: "message")
        #expect(JSONL.object(m ?? Data())?["real"] as? Bool == true)
    }

    @Test func escapedBackslashesDoNotSwallowTheClosingQuote() {
        let d = line(#"{"a":"ends with a backslash \\","message":{"ok":1}}"#)
        #expect(JSONL.object(JSONL.rawValue(d, topLevelKey: "message") ?? Data())?["ok"] as? Int == 1)
    }

    /// `toolUseResult` nests its own `message`; a first-match byte search would return the wrong one.
    @Test func onlyTheOutermostObjectsKeysMatch() {
        let d = line(#"{"toolUseResult":{"message":"inner"},"message":{"outer":true}}"#)
        let m = JSONL.rawValue(d, topLevelKey: "message")
        #expect(JSONL.object(m ?? Data())?["outer"] as? Bool == true)
    }

    @Test func findsEveryOccurrenceAtAnyDepthWhenAsked() {
        let d = line(#"{"file":{"dimensions":{"displayWidth":10,"displayHeight":20}},"other":{"dimensions":{"displayWidth":30,"displayHeight":40}}}"#)
        let all = JSONL.rawValues(d, key: "dimensions")
        #expect(all.count == 2)
        #expect(JSONL.object(all[0])?["displayWidth"] as? Int == 10)
        #expect(JSONL.object(all[1])?["displayWidth"] as? Int == 30)
    }

    @Test func missingKeysAndMalformedLinesReturnNil() {
        #expect(JSONL.rawValue(line(#"{"a":1}"#), topLevelKey: "message") == nil)
        #expect(JSONL.rawValue(line("not json"), topLevelKey: "message") == nil)
        #expect(JSONL.rawValue(Data(), topLevelKey: "message") == nil)
    }
}

@Suite(.sandboxedWrites)
struct ToolOutputAttributionTests {
    private func transcript(_ lines: [String]) -> URL {
        let dir = TestSandbox.tempDirectory("attribution")
        let f = dir.appending(path: "\(UUID().uuidString).jsonl")
        try? lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        return f
    }

    private func assistantWithToolUse(id: String, name: String) -> String {
        """
        {"type":"assistant","sessionId":"s1","cwd":"/tmp/p","timestamp":"2026-09-01T10:00:00.000Z","requestId":"r-\(id)","message":{"model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":5},"content":[{"type":"tool_use","id":"\(id)","name":"\(name)","input":{}}]}}
        """
    }

    /// The defect this replaces: the size of a result was the size of the LINE, and Claude Code writes the
    /// payload twice — once as the block the model saw, once under `toolUseResult`.
    @Test func onlyTheBlockTheModelSawIsCounted() throws {
        let text = String(repeating: "x", count: 400)
        let duplicate = String(repeating: "y", count: 40_000)
        let f = transcript([
            assistantWithToolUse(id: "t1", name: "Read"),
            """
            {"type":"user","timestamp":"2026-09-01T10:00:01.000Z","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"\(text)"}]},"toolUseResult":{"type":"text","file":{"content":"\(duplicate)"}}}
            """,
        ])
        let r = try #require(ClaudeTranscripts.parse(f))
        #expect(r.toolResultChars["Read"] == 400)
        #expect(r.toolResultImages["Read"] ?? 0 == 0)
    }

    @Test func imagesAreCountedByPixelsAndNeverAsCharacters() throws {
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        png.append(contentsOf: [0, 0, 0, 13])
        png.append(contentsOf: Array("IHDR".utf8))
        png.append(contentsOf: [0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x03, 0x00, 8, 6, 0, 0, 0])   // 1024 × 768
        png.append(Data(repeating: 0, count: 120_000))                                            // a screenshot-sized payload
        let b64 = png.base64EncodedString()
        let f = transcript([
            assistantWithToolUse(id: "t2", name: "Read"),
            """
            {"type":"user","timestamp":"2026-09-01T10:00:01.000Z","message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\(b64)"}}]}]},"toolUseResult":{"type":"image","file":{"base64":"\(b64)","dimensions":{"originalWidth":4096,"originalHeight":3072,"displayWidth":1024,"displayHeight":768}}}}
            """,
        ])
        let r = try #require(ClaudeTranscripts.parse(f))
        #expect(r.toolResultChars["Read"] ?? 0 == 0)          // the base64 is not text
        #expect(r.toolResultImages["Read"] == 1)
        #expect(r.toolResultImageTokens["Read"] == TokenEstimator.imageTokens(width: 1024, height: 768))
        #expect(r.imagesWithoutDimensions == 0)               // read from the image's own bytes
        // What the old attribution did: charge the base64 as characters. Even on this small fixture that is
        // an order of magnitude out; across the real corpus it overstates images 51-fold.
        #expect(r.toolResultImageTokens["Read"]! < b64.count / 40)
    }

    /// A sub-agent transcript carries no `toolUseResult`; the image still has to be measured.
    @Test func anImageWithoutTheSidecarIsStillMeasured() throws {
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        png.append(contentsOf: [0, 0, 0, 13])
        png.append(contentsOf: Array("IHDR".utf8))
        png.append(contentsOf: [0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 8, 6, 0, 0, 0])   // 512 × 256
        let b64 = png.base64EncodedString()
        let f = transcript([
            assistantWithToolUse(id: "t3", name: "Read"),
            """
            {"type":"user","timestamp":"2026-09-01T10:00:01.000Z","message":{"content":[{"type":"tool_result","tool_use_id":"t3","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\(b64)"}}]}]}}
            """,
        ])
        let r = try #require(ClaudeTranscripts.parse(f))
        #expect(r.toolResultImageTokens["Read"] == TokenEstimator.imageTokens(width: 512, height: 256))
        #expect(r.imagesWithoutDimensions == 0)
    }

    /// ToolSearch returns `tool_reference` blocks, which carry no text field and must contribute nothing
    /// rather than being counted as the whole line.
    @Test func blocksWithNoTextContributeNothing() throws {
        let f = transcript([
            assistantWithToolUse(id: "t4", name: "ToolSearch"),
            """
            {"type":"user","timestamp":"2026-09-01T10:00:01.000Z","message":{"content":[{"type":"tool_result","tool_use_id":"t4","content":[{"type":"tool_reference","tool_name":"Read"},{"type":"tool_reference","tool_name":"Edit"}]}]},"toolUseResult":{"padding":"zzzzzzzzzzzzzzzzzzzz"}}
            """,
        ])
        let r = try #require(ClaudeTranscripts.parse(f))
        #expect(r.toolCalls["ToolSearch"] == 1)
        #expect(r.toolResultChars["ToolSearch"] ?? 0 == 0)
    }

    @Test func errorsAndTimeoutsComeFromTheBlockNotTheLine() throws {
        let f = transcript([
            assistantWithToolUse(id: "t5", name: "Bash"),
            """
            {"type":"user","timestamp":"2026-09-01T10:00:01.000Z","message":{"content":[{"type":"tool_result","tool_use_id":"t5","is_error":true,"content":"Command timed out after 2m"}]}}
            """,
        ])
        let r = try #require(ClaudeTranscripts.parse(f))
        #expect(r.toolErrors["Bash"] == 1)
        #expect(r.toolTimeouts["Bash"] == 1)
    }
}

@Suite(.sandboxedWrites)
struct CodexOutputTests {
    /// Codex writes a tool result's `output` as a bare string on older rollouts and as a list of
    /// `{type, text}` parts on newer ones — 897 of 963 outputs on this Mac are lists. Reading only the string
    /// form charges those tools nothing, which is worse than the record envelope it replaced.
    @Test func outputTextReadsBothRolloutShapes() {
        #expect(CodexSessions.outputText("plain output") == "plain output")
        let parts: [[String: Any]] = [["type": "input_text", "text": "abc"], ["type": "input_text", "text": "de"]]
        #expect(CodexSessions.outputText(parts) == "abc\nde")
        #expect(CodexSessions.outputText(nil).isEmpty)
        #expect(CodexSessions.outputText(["type": "input_text"]).isEmpty)          // a shape we do not know
        #expect(CodexSessions.outputText([["type": "image"]]).isEmpty)             // parts with no text
    }
}

// MARK: - T1 · sub-agent and workflow roll-up

@Suite(.sandboxedWrites)
struct RunTreeTests {
    private func rec(_ id: String, parent: String? = nil, tokens: Int = 0, project: String = "/p") -> SessionRecord {
        var r = SessionRecord(agent: .claude, sessionId: id, projectPath: project, title: id, firstPrompt: "", startedAt: Date(), endedAt: Date(),
                              models: ["claude-opus-5"], usage: TokenUsage(input: tokens), costEstimate: Double(tokens) / 1000, turns: 1, userMessages: 1,
                              toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                              lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id)", transcriptBytes: 0, cliVersion: nil, gitBranch: nil,
                              isSubagent: parent != nil, source: nil, resumeCommand: nil)
        r.parentSessionId = parent
        return r
    }

    /// Every record lands in exactly one group, so the groups' tokens sum to the set's tokens — the property
    /// the quota card and the Doctor finding both depend on.
    @Test func everyRecordIsInExactlyOneGroup() {
        let records = [rec("s", tokens: 100), rec("c1", parent: "s", tokens: 10), rec("c2", parent: "s", tokens: 20), rec("g", parent: "c1", tokens: 5), rec("other", tokens: 7)]
        let groups = RunTree.groups(records)
        #expect(groups.count == 2)
        #expect(groups.reduce(0) { $0 + $1.tokens } == records.reduce(0) { $0 + $1.usage.total })
        let ids = groups.flatMap { [$0.root.id] + $0.descendants.map(\.id) }
        #expect(Set(ids).count == records.count)
    }

    /// A grandchild whose own parent is present must not root a group of its own. It did, and the quota card
    /// labelled it "spawned run of an earlier session" while the Doctor dropped it entirely.
    @Test func aGrandchildAttachesToItsParentNotToTheWindow() {
        let groups = RunTree.groups([rec("s", tokens: 1), rec("c", parent: "s", tokens: 1), rec("g", parent: "c", tokens: 1)])
        #expect(groups.count == 1)
        #expect(groups[0].root.sessionId == "s")
        #expect(groups[0].count == 2)
    }

    /// A run whose session started before the window still roots a group, and says so.
    @Test func aRunWhoseParentIsAbsentRootsItsOwnGroupAndIsMarked() {
        let groups = RunTree.groups([rec("c", parent: "gone", tokens: 3), rec("g", parent: "c", tokens: 4)])
        #expect(groups.count == 1)
        #expect(groups[0].rootIsOrphan)
        #expect(groups[0].tokens == 7)
        #expect(QuotaBurnRow(groups[0]).childCount == 1)
    }

    @Test func stampsAreRecomputedNotAccumulated() {
        var parent = rec("s", tokens: 100)
        parent.childUsage = TokenUsage(input: 999_999); parent.childCount = 7; parent.childCost = 42
        let out = SessionIndexer.rollUpChildren([parent, rec("c", parent: "s", tokens: 10)])
        let p = out.first { $0.sessionId == "s" }!
        #expect(p.childUsage.total == 10)
        #expect(p.childCount == 1)
    }

    /// A parent whose own transcript did not change still has to lose a child that left the index.
    @Test func aParentLosesTheStampWhenItsChildrenLeaveTheIndex() {
        var parent = rec("s", tokens: 100)
        parent.childUsage = TokenUsage(input: 500); parent.childCount = 2; parent.childCost = 1
        let out = SessionIndexer.rollUpChildren([parent])
        #expect(out[0].childCount == 0)
        #expect(out[0].childUsage.total == 0)
        #expect(out[0].childCost == nil)
    }

    /// Claude Code names a run's spawner in the sidecar as a bare agent id while the run's own id comes from
    /// its file name, which carries an `agent-` prefix. Linking the two verbatim resolved to nothing, and the
    /// run — with everything below it — fell out of its session's total: 29 runs and 28.8M tokens here.
    @Test func aDepthTwoRunLinksToItsSpawnerAcrossTheIdPrefix() throws {
        let root = TestSandbox.tempDirectory("depth2")
        let session = "11111111-2222-3333-4444-555555555555"
        let subagents = root.appending(path: "proj/\(session)/subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        func write(_ agent: String, meta: String, output: Int) throws {
            try #"{"type":"assistant","sessionId":"\#(session)","cwd":"/proj","timestamp":"2026-09-01T10:00:00.000Z","requestId":"r-\#(agent)","message":{"model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":\#(output)}}}"#
                .write(to: subagents.appending(path: "\(agent).jsonl"), atomically: true, encoding: .utf8)
            try meta.write(to: subagents.appending(path: "\(agent).meta.json"), atomically: true, encoding: .utf8)
        }
        try write("agent-aaa", meta: #"{"agentType":"general-purpose","spawnDepth":1}"#, output: 100)
        // The sidecar names the spawner WITHOUT the prefix, exactly as Claude Code writes it.
        try write("agent-bbb", meta: #"{"agentType":"general-purpose","spawnDepth":2,"parentAgentId":"aaa"}"#, output: 200)

        let ctx = ClaudeTranscripts.ChildContext(parentSessionId: session, workflowRunId: nil)
        let parent = try #require(ClaudeTranscripts.parse(subagents.appending(path: "agent-aaa.jsonl"), child: ctx))
        let child = try #require(ClaudeTranscripts.parse(subagents.appending(path: "agent-bbb.jsonl"), child: ctx))
        #expect(child.parentSessionId == "\(session):agent-aaa")
        #expect(child.parentSessionId == parent.sessionId)

        let rolled = SessionIndexer.rollUpChildren([parent, child])
        #expect(rolled.first { $0.sessionId == parent.sessionId }?.childCount == 1)
        #expect(RunTree.groups(rolled).count == 1)
    }

    /// The partition invariant has to survive a malformed parent chain, not merely document itself: two runs
    /// naming each other left both without a root and outside every subtree, so their tokens vanished.
    @Test func aCycleInTheParentChainCostsNoTokens() {
        let a = rec("a", parent: "b", tokens: 10)
        let b = rec("b", parent: "a", tokens: 20)
        let selfParent = rec("c", parent: "c", tokens: 7)
        let records = [a, b, selfParent, rec("s", tokens: 5)]
        let groups = RunTree.groups(records)
        #expect(groups.reduce(0) { $0 + $1.tokens } == records.reduce(0) { $0 + $1.usage.total })
        let ids = groups.flatMap { [$0.root.id] + $0.descendants.map(\.id) }
        #expect(Set(ids).count == records.count)
    }

    /// A run given its own git worktree reported that throwaway directory as a project of its own; 19 phantom
    /// project rows appeared here, 14 for folders that no longer exist.
    @Test func aRunInheritsItsSessionsProject() {
        var child = rec("c", parent: "s", tokens: 10, project: "")
        child.worktreePath = "/p/.claude/worktrees/wf_1"
        var worktreeRun = rec("w", parent: "s", tokens: 10, project: "/p/.claude/worktrees/wf_1")
        worktreeRun.worktreePath = "/p/.claude/worktrees/wf_1"
        let out = SessionIndexer.rollUpChildren([rec("s", tokens: 1, project: "/real"), child, worktreeRun])
        #expect(out.first { $0.sessionId == "c" }?.associatedProjectPath == "/real")
        #expect(out.first { $0.sessionId == "w" }?.associatedProjectPath == "/real")
        #expect(out.first { $0.sessionId == "c" }?.projectPath == "")
        #expect(out.first { $0.sessionId == "w" }?.projectPath == worktreeRun.projectPath)
    }
}

@Suite(.sandboxedWrites)
struct VendorCostTests {
    /// Claude Code 2.1.257 publishes its own total for the session, spawned runs included. Where it does,
    /// Herdway shows that number: a transcript-derived one cannot match it, because sub-agent transcripts
    /// record `output_tokens` as a mid-stream snapshot and lose 41 % of the spawned output.
    @Test func theAgentsOwnTotalIsUsedWhenItPublishesOne() throws {
        let dir = TestSandbox.tempDirectory("coststate")
        let f = dir.appending(path: "abc.jsonl")
        try [
            #"{"type":"assistant","sessionId":"abc","cwd":"/p","timestamp":"2026-09-01T10:00:00.000Z","requestId":"r1","message":{"model":"claude-opus-5","usage":{"input_tokens":100,"output_tokens":50}}}"#,
            #"{"type":"cost-state","sessionId":"abc","totalCostUSD":58.44231325,"startTime":1788601687017,"modelUsage":{"claude-opus-5[1m]":{"inputTokens":928,"outputTokens":573962,"cacheReadInputTokens":58267668,"cacheCreationInputTokens":1972792,"thinkingTokens":212527}}}"#,
        ].joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let r = try #require(ClaudeTranscripts.parse(f))
        #expect(r.vendorCostUSD == 58.44231325)
        #expect(r.costSource == .vendor)
        #expect(r.bestCost == 58.44231325)
        #expect(r.vendorUsage?.output == 573_962)
    }

    /// Without a published total, a session that spawned runs is a lower bound and has to say so.
    @Test func aSessionWithSpawnedRunsIsLabelledALowerBound() {
        var r = SessionRecord(agent: .claude, sessionId: "s", projectPath: "/p", title: "s", firstPrompt: "", startedAt: nil, endedAt: nil, models: [],
                              usage: TokenUsage(), costEstimate: 1, turns: 1, userMessages: 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                              agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                              transcriptPath: "/t", transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
        #expect(r.costSource == .estimated)
        r.childCount = 3; r.childCost = 2
        #expect(r.costSource == .lowerBound)
        #expect(r.bestCost == 3)
        #expect(r.costSourceNote.contains("lower bound"))
    }
}
