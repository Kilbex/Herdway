import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct SearchMemoryAuditTests {
    @Test(arguments: [0, 7, 36])
    func bufferedSearchFindingsRespectTheOverallPassageBudget(budget: Int) async throws {
        let url = SaidFixtures.write((0..<3).map { SaidFixtures.claudePrompt("Find the flock in passage \($0)", minute: $0) })
        let targets = (0..<12).map {
            TranscriptSearch.Target(id: "session-\($0)", agent: .claude, path: url.path, bytes: FS.fileSize(url))
        }
        let limits = TranscriptSearch.Limits(passagesPerSession: 3, passagesOverall: budget)
        let stream = TranscriptSearch.scan(targets, query: try #require(.init("flock")), limits: limits, workers: 4)
        // Producers can finish before the main actor gets to consume any findings.
        try await Task.sleep(for: .milliseconds(100))
        var seen = Set<String>(), retained = 0, matches = 0, released = 0
        for await finding in stream {
            #expect(seen.insert(finding.id).inserted)
            guard case .searched(let result) = finding.outcome else { Issue.record("fixture was not searched"); continue }
            matches += result.total
            retained += result.passages.count
            if result.passagesReleased {
                released += 1
                #expect(result.passages.isEmpty)
            }
        }
        #expect(seen.count == targets.count)
        #expect(matches == 36, "releasing snippets must preserve every match count")
        #expect(retained <= budget, "the stream itself must respect the cap before the UI consumes it")
        #expect(released == (budget == 36 ? 0 : budget == 0 ? 12 : 10))
    }
}

@MainActor @Suite(.sandboxedWrites)
struct TimelineRetryAuditTests {
    @Test func reopeningAFailedTimelineRetriesWithoutWaitingForARescan() async throws {
        let dir = TestSandbox.tempDirectory("timeline-retry")
        let url = dir.appending(path: "restored.jsonl")
        let record = SaidFixtures.record("restored", path: url.path)
        let store = TimelineStore(disk: TimelineCache(directory: dir.appending(path: "cache")))
        let key = "\(record.id)|same-index"
        let missing = try await store.load(record, key: key, calibration: ToolTokenCalibration())
        #expect(missing.key == nil)
        #expect(!missing.timeline.isComplete)
        _ = SaidFixtures.write([SaidFixtures.claudePrompt("A prompt"), SaidFixtures.claudeReply("An answer")],
                               url.lastPathComponent, in: dir)
        let recovered = try await store.load(record, key: key, calibration: ToolTokenCalibration())
        #expect(recovered.source == .built)
        #expect(recovered.timeline.isComplete)
        #expect(recovered.timeline.points.count == 1)
        await store.settle()
        #expect(try await store.load(record, key: key, calibration: ToolTokenCalibration()).source == .memory)
    }
}

@Suite(.sandboxedWrites)
struct MCPMemoryAuditTests {
    @Test(arguments: [false, true])
    func anOversizedStdioReplyFailsBeforeTheRequestDeadline(terminatedLine: Bool) async throws {
        let suffix = terminatedLine ? #"printf '\"}}\n'"# : ""
        let script = "IFS= read -r request\nprintf '{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"text\":\"'\n"
            + "/usr/bin/head -c 16777217 /dev/zero | /usr/bin/tr '\\000' x\n" + suffix + "\nsleep 3\n"
        let client = MCPStdioClient(executable: "/bin/sh", args: ["-c", script], env: ["PATH": "/usr/bin:/bin"], cwd: nil)
        try client.start()
        defer { client.stop() }
        do {
            _ = try await client.request("tools/list", timeout: 2)
            Issue.record("an oversized reply was accepted")
        } catch {
            #expect(String(describing: error).contains("exceeds"), "report the byte limit rather than a misleading timeout")
        }
    }

    @Test func theStdioLimitAppliesPerMessageAndARejectedClientCannotBeReused() async throws {
        let script = #"IFS= read -r request; i=0; while [ "$i" -lt 200 ]; do printf '%s\n' '{"method":"notification","params":{"text":"small"}}'; i=$((i + 1)); done; printf '%s\n' '{"id":1,"result":{"ok":true}}'; IFS= read -r request; printf '%200s' x; sleep 2"#
        let client = MCPStdioClient(executable: "/bin/sh", args: ["-c", script], env: ["PATH": "/usr/bin:/bin"], cwd: nil,
                                    maximumResponseBytes: 128)
        try client.start()
        defer { client.stop() }
        #expect(try await client.request("first", timeout: 2).bool("ok") == true)
        for method in ["oversize", "reuse"] {
            do {
                _ = try await client.request(method, timeout: 2)
                Issue.record("oversized stream was reused")
            } catch { #expect(String(describing: error).contains("exceeds")) }
        }
    }
}

@Suite struct SSEMemoryAuditTests {
    @Test(arguments: ["\n", "\r", "\r\n"])
    func eventBudgetsResetAtBoundariesAndIncludeEveryDataField(newline: String) {
        var decoder = ServerSentEventDecoder(maximumBytes: 15)
        let small = ["data:123", "data:ab", "", ""].joined(separator: newline)
        var events: [ServerSentEvent] = []
        for byte in (small + small).utf8 { if let event = decoder.consume(byte) { events.append(event) } }
        #expect(events.map(\.data) == ["123\nab", "123\nab"])
        #expect(!decoder.exceededLimit)
        for byte in ["data:123", "data:abc", "", ""].joined(separator: newline).utf8 { _ = decoder.consume(byte) }
        #expect(decoder.exceededLimit, "many short fields cannot evade the event limit")
        for byte in small.utf8 { #expect(decoder.consume(byte) == nil) }
    }

    @Test func anUnterminatedCommentIsAlsoBounded() {
        var decoder = ServerSentEventDecoder(maximumBytes: 128)
        for byte in (":" + String(repeating: "x", count: 128)).utf8 { _ = decoder.consume(byte) }
        #expect(decoder.exceededLimit)
    }
}

private final class MemoryAuditEndpoint: URLProtocol, @unchecked Sendable {
    static let host = "mcp.memory-audit.herdway-fixture.invalid"
    static let installed: Void = { URLProtocol.registerClass(MemoryAuditEndpoint.self) }()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let isStream = url.path == "/sse" || url.path == "/legacy-stream" || url.path == "/legacy-post"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": isStream ? "text/event-stream" : "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.path == "/legacy-post" {
            client?.urlProtocol(self, didLoad: Data("event: endpoint\ndata: /body\n\n".utf8))
            return
        }
        let json = "{\"id\":1,\"result\":{\"text\":\"" + String(repeating: "x", count: 4096) + "\"}}"
        let body = Data((isStream ? "data: " + json + "\n\n" : json).utf8)
        for start in stride(from: 0, to: body.count, by: 127) {
            client?.urlProtocol(self, didLoad: body[start..<min(body.count, start + 127)])
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite struct RemoteMCPMemoryAuditTests {
    @Test(arguments: ["/json", "/sse", "/legacy-stream", "/legacy-post"])
    func allRemoteResponsePathsEnforceTheByteLimit(path: String) async throws {
        _ = MemoryAuditEndpoint.installed
        let url = try #require(URL(string: "http://\(MemoryAuditEndpoint.host)\(path)"))
        let client: any MCPRemoteClient
        if path.hasPrefix("/legacy") { client = MCPSSEClient(url: url, headers: [:], maximumResponseBytes: 1024) }
        else { client = MCPHTTPClient(url: url, headers: [:], maximumResponseBytes: 1024) }
        defer { (client as? MCPSSEClient)?.close() }
        do {
            _ = try await client.request("tools/list", params: [:], timeout: 2, isNotification: false)
            Issue.record("oversized remote reply was accepted")
        } catch { #expect(String(describing: error).contains("exceeds")) }
    }

    @Test func aJSONBodyExactlyAtTheLimitIsAccepted() async throws {
        _ = MemoryAuditEndpoint.installed
        let json = "{\"id\":1,\"result\":{\"text\":\"" + String(repeating: "x", count: 4096) + "\"}}"
        let client = MCPHTTPClient(url: URL(string: "http://\(MemoryAuditEndpoint.host)/json")!, headers: [:], maximumResponseBytes: json.utf8.count)
        #expect(try await client.request("tools/list", timeout: 2).string("text")?.count == 4096)
    }
}

@Suite struct CacheAdmissionMemoryAuditTests {
    @Test func cacheAdmissionChecksStampsAndStillRejectsMalformedJSON() throws {
        var index = SessionIndex()
        index.priceTableVersion = Pricing.tableVersion
        let current = try #require(SessionIndexer.encodeCache(index))
        #expect(SessionIndexer.classifyCache(current).index != nil)
        index.builtBy = "older-build"
        let old = try #require(SessionIndexer.encodeCache(index))
        #expect(SessionIndexer.classifyCache(old).refusal == .otherBuild)
        #expect(SessionIndexer.classifyCache(old + Data(" invalid".utf8)).refusal == .unreadable)
        let malformed = Data("{\"builtBy\":\"\(CodeIdentity.buildFingerprint)\",\"priceTableVersion\":\(Pricing.tableVersion),\"sessions\":42}".utf8)
        #expect(SessionIndexer.classifyCache(malformed).refusal == .unreadable)
        let missingPrice = Data("{\"builtBy\":\"\(CodeIdentity.buildFingerprint)\",\"sessions\":42}".utf8)
        #expect(SessionIndexer.classifyCache(missingPrice).refusal == .unreadable)
    }
}
