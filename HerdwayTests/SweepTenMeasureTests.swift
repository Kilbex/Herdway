import Testing
import Foundation
@testable import Herdway

/// Regressions for the defects found in the 2026-09-15 review of the measurement subsystem: the MCP clients, the
/// quota trend, the history store, the image estimator, the tool-schema forecast and the Switches rows. Each was
/// confirmed to fail without its fix, and each states the shape of the file, server or vendor code that
/// produces it rather than a synthetic minimum.

// MARK: - Fixtures

/// An MCP endpoint served in-process, so the HTTP tests open no socket, go through no proxy and talk to no
/// server of anyone's. It answers only for `host`, and it is registered once for the whole process — the same
/// discipline as `TestSandbox.root` — so parallel tests cannot unregister it from under one another.
final class SweepTenMCPEndpoint: URLProtocol, @unchecked Sendable {
    static let host = "mcp.sweep-ten.herdway-fixture.invalid"
    static let installed: Void = { URLProtocol.registerClass(SweepTenMCPEndpoint.self) }()

    private var keepAlive: Timer?

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // A fresh client's first request is id 1, which is the id both bodies answer.
        let reply = #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","serverInfo":{"name":"fixture","version":"1"}}}"#
        switch url.path {
        case "/server-request-first":
            // The server's own request, numbered from its own counter, ahead of the reply — then the stream ends.
            let body = "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\r\n\r\n"
                + "event: message\r\ndata: \(reply)\r\n\r\n"
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        default:
            // A stream held open with `: ping` comments but no reply. The deadline must still fire;
            // a stream that has already replied is covered by HTTPResponseBoundaryTests.
            // The comments come from a timer on the loading thread's own run loop, which is where
            // `URLProtocol`'s client expects to be called.
            client?.urlProtocol(self, didLoad: Data(": ping\r\n\r\n".utf8))
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.client?.urlProtocol(self, didLoad: Data(": ping\r\n\r\n".utf8))
            }
            RunLoop.current.add(timer, forMode: .common)
            keepAlive = timer
        }
    }

    override func stopLoading() {
        keepAlive?.invalidate()
        keepAlive = nil
    }
}

private enum SweepTen {
    static let base = Date(timeIntervalSince1970: 1_788_800_000)

    static func claude(_ settings: [String: Any] = [:]) -> ClaudeConfig {
        ClaudeConfig(home: URL(fileURLWithPath: "/fixture/.claude"), userSettingsPath: "/fixture/.claude/settings.json", userSettings: settings)
    }

    static func codex(_ toml: String = "") -> CodexConfig {
        CodexConfig(home: URL(fileURLWithPath: "/fixture/.codex"), configPath: "/fixture/.codex/config.toml", text: toml)
    }

    static func record(id: String, model: String = "claude-opus-5", turns: Int = 3, effort: [String: Int] = [:],
                       maxChars: [String: Int] = [:]) -> SessionRecord {
        var r = SessionRecord(agent: .claude, sessionId: id, projectPath: "/p", title: id, firstPrompt: "",
                              startedAt: Date(), endedAt: Date(), models: [model], usage: TokenUsage(input: 10),
                              costEstimate: nil, turns: turns, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                              skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                              lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id)", transcriptBytes: 0,
                              cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
        r.effortByLevel = effort
        r.toolResultMaxChars = maxChars
        return r
    }

    static func index(_ records: [SessionRecord]) -> SessionIndex {
        var idx = SessionIndex()
        idx.sessions = records
        idx.coverage = [.claude: SessionCoverage()]
        return idx
    }
}

// MARK: - A server's own request is not the reply to Herdway's

/// Both MCP clients matched a reply by `id` alone. A server's requests to the client — `ping`, `roots/list`,
/// `sampling/createMessage` — carry an `id` from the server's own counter, which the MCP SDKs start at 0 while
/// Herdway starts at 1, so one of them can carry exactly the id of the request Herdway is waiting on. The stdio
/// client then completed `tools/list` with an empty result and the bench recorded `ok` with no tools; the HTTP
/// client picked the request out of the event stream the same way.
@Suite(.sandboxedWrites)
struct SweepTenMCPReplyMatchingTests {
    /// A stdio server in a dozen lines of sh: it answers `initialize`, and before its `tools/list` reply it sends
    /// the client a request of its own numbered with the same id.
    private func serverScript() throws -> URL {
        let script = TestSandbox.tempDirectory("mcp-server-request").appending(path: "server.sh")
        try #"""
        while IFS= read -r line; do
          id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18","serverInfo":{"name":"fixture","version":"1"},"capabilities":{"tools":{}}}}\n' "$id" ;;
            *'"method":"tools\/list"'*|*'"method":"tools/list"'*)
              printf '{"jsonrpc":"2.0","id":%s,"method":"ping"}\n' "$id"
              printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"a","inputSchema":{"type":"object"}},{"name":"b","inputSchema":{"type":"object"}},{"name":"c","inputSchema":{"type":"object"}}]}}\n' "$id" ;;
          esac
        done
        """#.write(to: script, atomically: true, encoding: .utf8)
        return script
    }

    @Test func aServerRequestSharingTheIdIsNotTakenAsTheToolsListReply() async throws {
        let client = MCPStdioClient(executable: "/bin/sh", args: [try serverScript().path],
                                    env: ProcessInfo.processInfo.environment, cwd: nil)
        try client.start()
        defer { client.stop() }
        let initialized = try await client.request("initialize", params: ["protocolVersion": "2025-06-18"], timeout: 10)
        #expect((initialized["serverInfo"] as? [String: Any])?["name"] as? String == "fixture")
        client.notify("notifications/initialized")
        let tools = try await MCPBench.listTools { try await client.request("tools/list", params: $0, timeout: 10) }
        #expect(tools.count == 3, "the server lists 3 tools; the bench took its ping as the reply and saw \(tools.count)")
    }

    @Test func aMalformedStdioReplyIsNotReportedAsAnEmptyResult() async throws {
        let script = TestSandbox.tempDirectory("mcp-malformed-reply").appending(path: "server.sh")
        try #"""
        while IFS= read -r line; do
          printf '{"jsonrpc":"2.0","id":1,"result":null}\n'
        done
        """#.write(to: script, atomically: true, encoding: .utf8)
        let client = MCPStdioClient(executable: "/bin/sh", args: [script.path],
                                    env: ProcessInfo.processInfo.environment, cwd: nil)
        try client.start()
        defer { client.stop() }
        do {
            _ = try await client.request("initialize", timeout: 5)
            Issue.record("a null result was accepted as an empty successful response")
        } catch let error as MCPError {
            #expect(error.description == "invalid JSON-RPC response")
        }
    }

    @Test func aToolsListWithoutAToolsArrayIsNotReportedAsNoTools() async {
        await #expect(throws: MCPError.self) {
            try await MCPBench.listTools { _ in [:] }
        }
    }

    @Test func aServerRequestAheadOfTheReplyOnAnEventStreamIsNotTheReply() async throws {
        _ = SweepTenMCPEndpoint.installed
        let client = MCPHTTPClient(url: URL(string: "http://\(SweepTenMCPEndpoint.host)/server-request-first")!, headers: [:])
        let result = try await client.request("initialize", timeout: 10)
        #expect((result["serverInfo"] as? [String: Any])?["name"] as? String == "fixture", "\(result)")
    }

    /// JSON-RPC 2.0's own line: a request or notification names a method, a response never does.
    @Test func onlyAMessageWithoutAMethodIsAResponse() {
        #expect(JSONRPC.isResponse(["jsonrpc": "2.0", "id": 2, "result": [String: Any]()]))
        #expect(JSONRPC.isResponse(["jsonrpc": "2.0", "id": 2, "error": ["code": -32601, "message": "nope"]]))
        #expect(!JSONRPC.isResponse(["jsonrpc": "2.0", "id": 2, "method": "roots/list"]))
        #expect(!JSONRPC.isResponse(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"]))
    }
}

// MARK: - An HTTP bench ends at its timeout even when the stream does not

/// `URLRequest.timeoutInterval` is an idle timeout. A server that answers on an event stream and keeps it open
/// with keep-alive comments resets it on every comment, and `data(for:)` waits for a body that never ends: the
/// bench never returned, `isBenching` stayed set, and every later bench was refused until Herdway was quit.
@Suite(.sandboxedWrites)
struct SweepTenHTTPDeadlineTests {
    @Test func aStreamKeptOpenByKeepAlivesStillEndsAtTheTimeout() async {
        _ = SweepTenMCPEndpoint.installed
        let client = MCPHTTPClient(url: URL(string: "http://\(SweepTenMCPEndpoint.host)/keep-alive")!, headers: [:])
        let started = Date()
        // The watchdog is the test's own bound: without one, the defect under test would hang the suite.
        let outcome = await withTaskGroup(of: String.self) { group in
            group.addTask {
                do { _ = try await client.request("initialize", timeout: 1); return "returned" }
                catch { return "threw: \(error)" }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(15))
                return "still waiting after 15 s"
            }
            let first = await group.next() ?? "nothing"
            group.cancelAll()
            return first
        }
        #expect(outcome == "threw: timed out after 1 s waiting for initialize", "\(outcome)")
        #expect(Date().timeIntervalSince(started) < 10)
    }
}

// MARK: - The pace sentence reads one clock

/// The emptiness was measured from the newest sample and the reset from `now`. Codex writes a sample per turn,
/// so after an idle stretch the two clocks were a day and more apart, and the card named the reset as coming
/// first for a window its own arithmetic emptied before it. The numbers are powers of two so every duration is
/// exact: 25 points in 102,400 s is one point per 4,096 s.
@Suite(.sandboxedWrites)
struct SweepTenPaceClockTests {
    private func sentence(newestSampleAge: TimeInterval, resetsIn: TimeInterval) throws -> String {
        let now = SweepTen.base
        let newest = now.addingTimeInterval(-newestSampleAge)
        let window = try #require(QuotaFixtures.codexWindow(at: now, usedPercent: 50, resetsAt: now.addingTimeInterval(resetsIn)))
        let run = [
            QuotaFixtures.sample(window.id, at: newest.addingTimeInterval(-102_400), used: 25, resets: window.resetsAt),
            QuotaFixtures.sample(window.id, at: newest, used: 50, resets: window.resetsAt),
        ]
        return try #require(QuotaTrend.pace(in: run, window: window, now: now))
    }

    /// The newest sample is a day and a half old. At the measured pace the remaining 50 points last 204,800 s
    /// from that sample, which is 75,200 s — 20 h 53 m — from now, and the reset is two days away: it does not
    /// come first. The old sentence said "would be empty in 2d 8h. It resets in 2d first."
    @Test func theEmptinessIsCountedFromNowSoTheResetIsNotNamedFirst() throws {
        let s = try sentence(newestSampleAge: 129_600, resetsIn: 172_800)
        #expect(s.contains("would be empty in 20h 53m."), "\(s)")
        #expect(!s.contains("first"), "\(s)")
    }

    /// Three days on, the same arithmetic has already run out — and round 9 changed what is said about it.
    ///
    /// "At that pace the window would already be empty" was the whole sentence, printed two lines under a card
    /// reading a percentage the vendor last wrote. On this Mac that pair read "41 % remaining capacity" over
    /// "would already be empty", and nothing on screen reconciled them. The reason is the age of the newest
    /// reading, which is 3 d here against 2d 8h of projected life, so the age is what the sentence names. The
    /// old wording is kept for a reading younger than `minimumPaceSpan` — see
    /// `aFreshReadingStillSaysTheWindowWouldAlreadyBeEmpty` in `RoundNineTests`.
    @Test func aPaceThatHasRunOutOnAStaleReadingNamesTheAge() throws {
        let s = try sentence(newestSampleAge: 259_200, resetsIn: 172_800)
        #expect(s == "Spent 25 points in 1.2 d — at that pace the window would have emptied within 2d 8h of that reading. The newest reading is 3d old; the figure above is what Codex last wrote.", "\(s)")
    }

    /// With the newest sample taken now, nothing changes: the reset two days away does come first.
    @Test func aFreshSampleReadsAsItAlwaysDid() throws {
        let s = try sentence(newestSampleAge: 0, resetsIn: 172_800)
        #expect(s == "Spent 25 points in 1.2 d — at that pace the window would be empty in 2d 8h. It resets in 2d first.", "\(s)")
    }
}

// MARK: - A reset time that jumps back is a boundary too

/// Two ChatGPT accounts on one plan write one window id, and their samples interleave with `resets_at` jumping
/// back and forth by days. Only a forward move broke a run, so the pace was averaged across both counters. The
/// shape is this Mac's `codex|codex|10080|plus` samples of 2026-09-10: one account at 16 % resetting on the
/// 17th, the other at 26 % resetting 53 hours earlier, three and a half hours later.
@Suite(.sandboxedWrites)
struct SweepTenResetJumpTests {
    private let resetA = SweepTen.base.addingTimeInterval(7 * 86_400)
    private var resetB: Date { resetA.addingTimeInterval(-53 * 3600) }

    @Test func aResetTimeThatMovesBackIsABreak() {
        let a = QuotaFixtures.sample("w", at: SweepTen.base, used: 16, resets: resetA)
        let b = QuotaFixtures.sample("w", at: SweepTen.base.addingTimeInterval(3.5 * 3600), used: 26, resets: resetB)
        #expect(QuotaTrend.breaks(a, b, quietGap: nil))
        #expect(QuotaTrend.breaks(b, a, quietGap: nil))
        // Codex's own jitter, in either direction, is still the same window.
        let jitter = QuotaFixtures.sample("w", at: SweepTen.base.addingTimeInterval(60), used: 16, resets: resetA.addingTimeInterval(-13))
        #expect(!QuotaTrend.breaks(a, jitter, quietGap: nil))
    }

    @Test func twoAccountsOnOnePlanDoNotMakeOnePace() throws {
        let opened = SweepTen.base
        let at = opened.addingTimeInterval(4.4 * 3600)
        let window = try #require(QuotaFixtures.codexWindow(at: at, usedPercent: 26, resetsAt: resetB))
        let samples = [
            QuotaFixtures.sample(window.id, at: opened, used: 0, resets: resetA),
            QuotaFixtures.sample(window.id, at: opened.addingTimeInterval(3000), used: 16, resets: resetA),
            QuotaFixtures.sample(window.id, at: at, used: 26, resets: resetB),
        ]
        let trend = QuotaHistorySnapshot(series: [window.id: samples]).trend(for: window, at: at)
        #expect(trend.pace == nil, "a pace across two accounts' counters: \(trend.pace ?? "")")
        #expect(QuotaTrend.sinceLastReset(samples).count == 1)
    }
}

// MARK: - A non-finite reset time cannot stop the history store saving

/// `JSONSerialization` refuses a line containing `1e400` but reads `-1e400` as −∞. `isUsable` never looked at
/// `resetsAt`, so such a sample reached the store, `JSONEncoder` threw on it, and `save` swallowed the error —
/// from then on nothing the store gained was written.
@Suite(.sandboxedWrites)
struct SweepTenQuotaSampleFiniteTests {
    @Test func aResetTimeTheChartCannotPlaceMakesTheSampleUnusable() {
        let now = SweepTen.base
        #expect(!QuotaSample(window: "w", at: now, usedPercent: 5, resetsAt: Date(timeIntervalSince1970: -.infinity)).isUsable)
        #expect(!QuotaSample(window: "w", at: now, usedPercent: 5, resetsAt: Date(timeIntervalSince1970: .nan)).isUsable)
        #expect(!QuotaSample(window: "w", at: now, usedPercent: 5, resetsAt: Date(timeIntervalSince1970: 1e300)).isUsable)
        #expect(QuotaSample(window: "w", at: now, usedPercent: 5, resetsAt: now.addingTimeInterval(86_400)).isUsable)
        #expect(QuotaSample(window: "w", at: now, usedPercent: 5, resetsAt: nil).isUsable)
    }

    /// Through the collector the index walk and the backfill use, from a line in the shape Codex writes.
    @Test func aRolloutLineWithAnOverflowingResetTimeIsDroppedAndTheRestStillEncodes() throws {
        let now = SweepTen.base
        let reset = now.addingTimeInterval(86_400)
        let good = QuotaFixtures.tokenCount(at: now, usedPercent: 12, resetsAt: reset)
        let poisoned = QuotaFixtures.tokenCount(at: now.addingTimeInterval(120), usedPercent: 13, resetsAt: reset)
            .replacingOccurrences(of: "\"resets_at\":\(Int(reset.timeIntervalSince1970))", with: "\"resets_at\":-1e400")
        // The premise: the line parses, and the reset time it yields is −∞.
        let rl = try #require((JSONL.object(Data(poisoned.utf8))?["payload"] as? [String: Any])?["rate_limits"] as? [String: Any])
        #expect((rl["primary"] as? [String: Any])?["resets_at"] as? Double == -.infinity)

        var collector = QuotaHistory.SampleCollector()
        collector.add(line: Data(good.utf8))
        collector.add(line: Data(poisoned.utf8))
        #expect(collector.samples.count == 1)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970   // the store's own strategy
        #expect(throws: Never.self) { try encoder.encode(collector.samples) }
    }
}

// MARK: - An image size read from a file cannot trap the index pass

/// `imageTokens` multiplied the two patch counts unchecked, and the sizes come from files: an image header, or
/// the `dimensions` Claude Code records beside a Read. `"displayWidth": 100000000000` overflowed and trapped
/// inside the session index pass, on every launch while the transcript stayed on disk.
@Suite(.sandboxedWrites)
struct SweepTenImageTokenBoundTests {
    private let bounded = 2_341 * 2_341   // ⌈65,535 / 28⌉²

    @Test func anAbsurdSizeIsBoundedRatherThanATrap() {
        #expect(TokenEstimator.imageTokens(width: 100_000_000_000, height: 100_000_000_000) == bounded)
        #expect(TokenEstimator.imageTokens(width: .max, height: .max) == bounded)
        #expect(!bounded.multipliedReportingOverflow(by: 1_000_000).overflow, "a million such images still sum")
        // Every size a real image has is charged as before.
        #expect(TokenEstimator.imageTokens(width: 1944, height: 1678) == 4200)
        #expect(TokenEstimator.imageTokens(width: 2000, height: 2000) == 5184)
        #expect(TokenEstimator.imageTokens(width: 10672, height: 4000) == 382 * 143)
    }

    /// The path that crashed: an image block whose bytes are no format Herdway reads, so the size recorded under
    /// `toolUseResult` is used, and that size is absurd.
    @Test func aTranscriptRecordingAnAbsurdSizeIsIndexed() throws {
        let unreadable = Data(repeating: 0x42, count: 64).base64EncodedString()
        let dir = TestSandbox.tempDirectory("image-bound")
        let f = dir.appending(path: "\(UUID().uuidString).jsonl")
        try [
            #"{"type":"assistant","sessionId":"s1","cwd":"/tmp/p","timestamp":"2026-09-01T10:00:00.000Z","requestId":"r-t1","message":{"model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":5},"content":[{"type":"tool_use","id":"t1","name":"Read","input":{}}]}}"#,
            #"{"type":"user","timestamp":"2026-09-01T10:00:01.000Z","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(unreadable)"}}]}]},"toolUseResult":{"type":"image","file":{"dimensions":{"displayWidth":100000000000,"displayHeight":100000000000}}}}"#,
        ].joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let r = try #require(ClaudeTranscripts.parse(f))
        #expect(r.toolResultImages["Read"] == 1)
        #expect(r.toolResultImageTokens["Read"] == bounded)
        #expect(r.imagesWithoutDimensions == 0)
    }
}

// MARK: - The Model row names the same model on every launch

/// `effectiveModel` took `byModel.max(by:)`, the first maximum in the dictionary's own order. Swift seeds that
/// order per dictionary, so two models with the same turn count named a different model from one launch to the
/// next — and the effort row compares the file with the level `modelSettings` pins for *that* model.
@Suite(.sandboxedWrites)
struct SweepTenModelRowTieTests {
    /// A hundred and twenty-eight models on one turn count, so an order that merely happens to be stable in this
    /// process cannot also happen to put the first name first.
    @Test func tiedModelsNameTheSameModelEveryTime() throws {
        let models = (0..<128).map { String(format: "claude-tie-model-%03d", $0) }
        var named = Set<String>()
        for _ in 0..<10 {
            let rows = SwitchInventory.build(inventory: Inventory(),
                                             sessions: SweepTen.index(models.shuffled().enumerated().map { SweepTen.record(id: "s\($0.offset)", model: $0.element, turns: 12) }),
                                             bench: [:], forecasts: [:], claude: SweepTen.claude(), codex: SweepTen.codex(), environment: [:])
            named.insert(try #require(rows.first { $0.agent == .claude && $0.key == "model" }).effective ?? "none")
        }
        #expect(named.count == 1, "one set of records named \(named.count) different models: \(named.sorted().prefix(3))")
        #expect(named.first?.hasPrefix("tie-model-000 on ") == true, "\(named.sorted().prefix(3))")
    }

    /// The consequence past the Model row: the effort pinned for the model in force decides the agreement.
    @Test func theEffortRowComparesWithTheSamePinEveryTime() throws {
        let settings: [String: Any] = ["modelSettings": ["claude-tie-a": ["effortLevel": "high"], "claude-tie-b": ["effortLevel": "low"]]]
        var agreements = Set<String>()
        for i in 0..<20 {
            let pair = [SweepTen.record(id: "a", model: "claude-tie-a", turns: 12, effort: ["high": 12]),
                        SweepTen.record(id: "b", model: "claude-tie-b", turns: 12, effort: ["high": 12])]
            let rows = SwitchInventory.build(inventory: Inventory(), sessions: SweepTen.index(i % 2 == 0 ? pair : pair.reversed()),
                                             bench: [:], forecasts: [:], claude: SweepTen.claude(settings), codex: SweepTen.codex(), environment: [:])
            agreements.insert(try #require(rows.first { $0.agent == .claude && $0.key == "effortLevel" }).agreement.rawValue)
        }
        #expect(agreements == ["agrees"], "\(agreements)")
    }
}

// MARK: - An output cap is compared with the cap Claude Code applies

/// Claude Code 2.1.272 declares `bashOutputMaxChars` and `taskOutputMaxChars` as `int().positive()` and clamps
/// them with `HDt(e) = Math.min(Math.max(e, 4000), 128000)`. The row compared results with the file's number.
@Suite(.sandboxedWrites)
struct SweepTenOutputCapClampTests {
    private func row(_ key: String, configured: Int, largest: [String: Int]) throws -> SwitchRecord {
        let rows = SwitchInventory.build(inventory: Inventory(), sessions: SweepTen.index([SweepTen.record(id: "s1", maxChars: largest)]),
                                         bench: [:], forecasts: [:], claude: SweepTen.claude([key: configured]),
                                         codex: SweepTen.codex(), environment: [:])
        return try #require(rows.first { $0.key == key })
    }

    @Test func theCapInForceIsTheClampedValue() {
        #expect(SwitchInventory.outputCapRange == 4_000...128_000)
        #expect(SwitchInventory.outputCapInForce(500_000) == 128_000)
        #expect(SwitchInventory.outputCapInForce(1_000) == 4_000)
        #expect(SwitchInventory.outputCapInForce(30_000) == 30_000)
        #expect(SwitchInventory.outputCapInForce(0) == nil)
        #expect(SwitchInventory.outputCapInForce(-5) == nil)
        #expect(SwitchInventory.outputCapInForce(nil) == nil)
    }

    /// 500,000 in the file is 128,000 in force, and results arriving at 128,000 are arriving at the cap.
    @Test func resultsAtTheUpperClampAreTruncation() throws {
        let cap = try row("bashOutputMaxChars", configured: 500_000, largest: ["Bash": 128_000])
        #expect(cap.note?.contains("truncating output") == true, "\(cap.note ?? "")")
        #expect(cap.configured == "500,000 chars (Claude Code clamps it to 128,000)")
    }

    /// 1,000 in the file is 4,000 in force, and a 2,000-character result is nowhere near it.
    @Test func aResultUnderTheLowerClampIsNotTruncation() throws {
        let cap = try row("taskOutputMaxChars", configured: 1_000, largest: ["Agent": 2_000])
        #expect(cap.note?.contains("not binding") == true, "\(cap.note ?? "")")
        #expect(cap.configured == "1,000 chars (Claude Code clamps it to 4,000)")
    }

    /// Zero is discarded and the default applies; it is not a cap every result has reached.
    @Test func aValueClaudeCodeDiscardsIsNotACap() throws {
        let cap = try row("bashOutputMaxChars", configured: 0, largest: ["Bash": 900])
        #expect(cap.note?.contains("so it is truncating output") == false, "\(cap.note ?? "")")
        #expect(cap.note?.contains("its own default applies") == true, "\(cap.note ?? "")")
    }
}

// MARK: - The tool-schema forecast charges the tools the agent exposes

/// Codex filters a server's tools by `enabled_tools` and `disabled_tools` before any reach a request (codex-rs
/// `ToolFilter`), and Antigravity by `enabledTools` and `disabledTools`. The forecast and the Doctor charged every
/// tool the bench listed, so the Doctor's advice to set `enabled_tools` could never move either of them.
@Suite(.sandboxedWrites)
struct SweepTenExposedToolsTests {
    private func server(_ agent: AgentKind, name: String, allow: [String] = [], deny: [String] = []) -> MCPServerRecord {
        MCPServerRecord(agent: agent, scope: .user, projectPath: nil, pluginId: nil, name: name, transport: .stdio,
                        command: "/bin/echo", args: [], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [],
                        enabled: true, enabledReason: nil, sourceFile: "/fixture/config", startupTimeoutSec: nil,
                        toolTimeoutSec: nil, toolAllowList: allow, toolDenyList: deny, resolvedCommand: "/bin/echo",
                        commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    /// Three tools of 3,000 schema tokens each: 9,000 in all, over the Doctor's 5,000 line; one of them is not.
    private func bench(_ s: MCPServerRecord) -> MCPBenchResult {
        MCPBenchResult(serverId: s.id, date: Date(), ok: true, error: nil, initializeMs: 50, toolsListMs: 5, totalMs: 60,
                       toolCount: 3, resourceCount: 0, promptCount: 0, schemaBytes: 36_000, schemaTokensEstimate: 9_000,
                       serverName: nil, serverVersion: nil, protocolVersion: nil,
                       tools: ["a", "b", "c"].map { MCPToolInfo(name: $0, description: "", schemaTokensEstimate: 3_000, schemaBytes: 12_000) },
                       stderrTail: "", resolvedCommand: "/bin/echo")
    }

    private func mcpItem(_ agent: AgentKind, _ s: MCPServerRecord) throws -> ContextItem {
        var inv = Inventory()
        inv.mcpServers = [s]
        var cache = ContextForecaster.FileTokenCache()
        let r = ContextForecaster.projectItems(agent: agent, project: "/fixture/p", inv: inv, bench: [s.id: bench(s)],
                                               claude: SweepTen.claude(), codex: SweepTen.codex(), claudeWindow: 200_000, cache: &cache)
        return try #require(r.items.first { $0.category == .mcpTools && $0.label.hasPrefix(s.name) })
    }

    @Test func codexIsChargedOnlyForTheToolsItsListsExpose() throws {
        let allowed = try mcpItem(.codex, server(.codex, name: "allow", allow: ["a"]))
        #expect(allowed.tokens == 3_000)
        #expect(allowed.label == "allow (1 of 3 tools)")
        let denied = try mcpItem(.codex, server(.codex, name: "deny", deny: ["c"]))
        #expect(denied.tokens == 6_000)
        let whole = try mcpItem(.codex, server(.codex, name: "whole"))
        #expect(whole.tokens == 9_000)
        #expect(whole.label == "whole (3 tools)")
    }

    /// Antigravity's `mcp_config.json` lists, read from its camel-case keys: a denied tool is out, an allow-list keeps
    /// what it names, exactly.
    @Test func antigravityIsChargedOnlyForTheToolsItsListsExpose() throws {
        let f = MCPFields(json: ["command": "/bin/echo", "enabledTools": ["a", "b"], "disabledTools": ["b"]])
        #expect(f.allow == ["a", "b"] && f.deny == ["b"])
        let s = server(.antigravity, name: "ag", allow: f.allow, deny: f.deny)
        #expect(ContextForecaster.exposedTools(bench(s), server: s).count == 1)
        #expect(try mcpItem(.antigravity, s).tokens == 3_000)
        let call = server(.antigravity, name: "ag2", allow: ["b(ls)"])
        #expect(ContextForecaster.exposedTools(bench(call), server: call).count == 0, "no `name(…)` form outside Gemini CLI")
    }

    /// Claude Code reads neither pair of keys, so a list found in its config is not a list in force.
    @Test func anAgentThatIgnoresTheListsIsChargedWhole() throws {
        let s = server(.claude, name: "claude-server", allow: ["a"])
        #expect(ContextForecaster.exposedTools(bench(s), server: s).tokens == 9_000)
        #expect(try mcpItem(.claude, s).tokens == 9_000)
    }

    /// The Doctor counts the same tools: the finding that tells a Codex user to set `enabled_tools` clears once
    /// they have.
    @Test func theDoctorsSchemaFindingCountsTheSameTools() async {
        let trimmed = server(.codex, name: "trimmed", allow: ["a"])
        let whole = server(.codex, name: "untrimmed")
        var inv = Inventory()
        inv.mcpServers = [trimmed, whole]
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:],
                                                     bench: [trimmed.id: bench(trimmed), whole.id: bench(whole)],
                                                     disk: DiskReport(), environment: [:])
        #expect(!findings.contains { $0.id == "mcp.bench.tokens.\(trimmed.id)" })
        #expect(findings.contains { $0.id == "mcp.bench.tokens.\(whole.id)" })
    }
}
