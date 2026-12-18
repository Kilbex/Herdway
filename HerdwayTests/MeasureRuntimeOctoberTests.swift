import Foundation
import Testing
@testable import Herdway

/// A server that negotiates one protocol version and rejects headers naming another. The unique host
/// confines the fixture to these requests without any socket or configured server.
private final class OctoberMCPVersionEndpoint: URLProtocol, @unchecked Sendable {
    static let host = "mcp.october-version.herdway-fixture.invalid"
    static let installed: Void = { URLProtocol.registerClass(OctoberMCPVersionEndpoint.self) }()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                bytes.append(contentsOf: buffer.prefix(count))
            }
        }
        let message = JSONL.object(bytes) ?? [:]
        let method = message["method"] as? String ?? ""
        let version = url.lastPathComponent
        let header = request.value(forHTTPHeaderField: "MCP-Protocol-Version")
        let accepted = method == "initialize" ? (header == nil || header == version) : header == version
        let notification = method == "notifications/initialized"
        let status = accepted ? (notification ? 202 : 200) : 400
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if status == 200 {
            var result: [String: Any] = method == "initialize"
                ? ["protocolVersion": version, "capabilities": ["tools": [:]]]
                : ["tools": [["name": "fixture"]], "receivedProtocolVersion": header ?? ""]
            if method == "tools/list", version == "page-limit" || version == "cursor-loop" {
                let page = Int(message.dict("params")?.string("cursor") ?? "0") ?? 0
                result["nextCursor"] = version == "cursor-loop" ? "repeat" : String(page + 1)
            }
            let reply: [String: Any] = ["jsonrpc": "2.0", "id": message["id"] ?? NSNull(), "result": result]
            client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.sandboxedWrites)
struct MeasureRuntimeOctoberTests {
    @Test func unreadableUsageDoesNotDisplaceAUsableQuotaReading() throws {
        let now = Date()
        for invalid in [-1, Double.nan, Double.infinity] {
            let utilization: [String: Any] = [
                "limits": [["kind": "session", "percent": invalid]],
                "five_hour": ["utilization": 85], "seven_day": ["utilization": invalid]
            ]
            let claude = QuotaReader.parseClaude(["fetchedAtMs": now.timeIntervalSince1970 * 1000,
                                                  "utilization": utilization], source: "fixture")
            #expect(claude.map(\.usedPercent) == [85])
            let legacy = try #require(claude.first)
            #expect(legacy.fetchedAt == nil)
            let codex = QuotaReader.mergeCodex([
                .init(rateLimits: ["primary": ["used_percent": 104.2]], at: now.addingTimeInterval(-60), source: "older"),
                .init(rateLimits: ["primary": ["used_percent": invalid]], at: now, source: "newer")
            ], now: now)
            #expect(codex.windows.map(\.usedPercent) == [104.2])
            #expect(codex.windows.first?.source == "older")
        }
    }

    @Test func quotaWarningsAndResetRemindersNameTheLimitFamily() {
        let now = Date()
        let weekly = ["used_percent": 87.0, "window_minutes": 10_080.0,
                      "resets_at": now.addingTimeInterval(3600).timeIntervalSince1970]
        let windows = QuotaReader.parseCodexRateLimits(["secondary": weekly], fetchedAt: now, source: "fixture")
            + QuotaReader.parseCodexRateLimits(["limit_id": "spark", "limit_name": "Spark", "secondary": weekly],
                                               fetchedAt: now, source: "fixture")
        let result = QuotaNotifier.decide(QuotaSnapshot(windows: windows), ledger: .init(), at: now)
        for notices in [result.deliver, result.schedule] {
            #expect(notices.count == 2)
            #expect(notices.filter { $0.title.contains("Spark") }.count == 1)
        }
    }

    @Test func aToolPageLimitDoesNotReportAPartialInventoryAsComplete() async {
        await #expect(throws: MCPError.self) {
            _ = try await MCPBench.listTools { params in
                let page = Int(params["cursor"] as? String ?? "0") ?? 0
                return ["tools": [["name": "tool-\(page)"]], "nextCursor": String(page + 1)]
            }
        }
    }

    @Test func aToolCountLimitDoesNotReportAPartialInventoryAsComplete() async {
        await #expect(throws: MCPError.self) {
            _ = try await MCPBench.listTools { params in
                let page = Int(params["cursor"] as? String ?? "0") ?? 0
                return ["tools": (0..<1_000).map { ["name": "tool-\(page)-\($0)"] },
                        "nextCursor": String(page + 1)]
            }
        }
    }

    @Test func aToolListCanFinishOnTheLastAllowedPage() async throws {
        let tools = try await MCPBench.listTools { params in
            let page = Int(params["cursor"] as? String ?? "0") ?? 0
            var result: [String: Any] = ["tools": [["name": "tool-\(page)"]]]
            if page + 1 < MCPBench.maxToolPages { result["nextCursor"] = String(page + 1) }
            return result
        }
        #expect(tools.count == MCPBench.maxToolPages)
    }

    @Test func anIncompleteBenchDoesNotPublishToolMeasurements() async {
        _ = OctoberMCPVersionEndpoint.installed
        let fields = MCPFields(json: ["type": "http", "url": "http://\(OctoberMCPVersionEndpoint.host)/page-limit"])
        let server = MCPScanner.record(name: "pagination", fields: fields, agent: .cursor, scope: .user,
                                       projectPath: nil, pluginId: nil, sourceFile: "/fixture/mcp.json",
                                       enabled: true, enabledReason: nil)
        let result = await MCPBench.run(server, timeout: 2)
        #expect(!result.ok)
        #expect(result.error?.contains("incomplete") == true)
        #expect(result.toolCount == 0)
        #expect(result.tools.isEmpty)
        #expect(result.schemaTokensEstimate == 0)
        #expect(result.isBenchLimit, "Herdway's own cap must not recommend disabling a working server")
        #expect(DiagnosticReport.benchFailureKind(result.error ?? "") == "tools/list limit reached (50 pages)")
    }

    /// Claude Code 2.1.294 stops after 20 pages and keeps them; Codex's default Legacy mode reads one page. The bench
    /// measures what the agent loads, so a server with more pages is neither a failure nor charged pages the agent
    /// never reads.
    @Test(arguments: [(AgentKind.claude, 20), (AgentKind.codex, 1)])
    func aPaginatedServerIsMeasuredAsTheAgentReadsIt(_ agent: AgentKind, _ pages: Int) async {
        _ = OctoberMCPVersionEndpoint.installed
        let fields = MCPFields(json: ["type": "http", "url": "http://\(OctoberMCPVersionEndpoint.host)/page-limit"])
        let server = MCPScanner.record(name: "pagination", fields: fields, agent: agent, scope: .user,
                                       projectPath: nil, pluginId: nil, sourceFile: "/fixture/settings.json",
                                       enabled: true, enabledReason: nil)
        let result = await MCPBench.run(server, timeout: 2)
        #expect(result.ok, "\(result.error ?? "")")
        #expect(result.toolCount == pages)
    }

    @Test(arguments: AgentKind.allCases)
    func aRepeatedCursorIsNotAServerThatFailedToStart(_ agent: AgentKind) async {
        _ = OctoberMCPVersionEndpoint.installed
        let fields = MCPFields(json: ["type": "http", "url": "http://\(OctoberMCPVersionEndpoint.host)/cursor-loop"])
        let server = MCPScanner.record(name: "pagination", fields: fields, agent: agent, scope: .user,
                                       projectPath: nil, pluginId: nil, sourceFile: "/fixture/settings.json",
                                       enabled: true, enabledReason: nil)
        let result = await MCPBench.run(server, timeout: 2)
        #expect(result.ok, "\(result.error ?? "")")
        #expect(result.toolCount >= 1)
    }

    @Test(arguments: ["2025-03-26", "2025-06-18"])
    func httpRequestsUseTheNegotiatedMCPProtocolVersion(_ version: String) async throws {
        _ = OctoberMCPVersionEndpoint.installed
        let url = URL(string: "http://\(OctoberMCPVersionEndpoint.host)/\(version)")!
        let client = MCPHTTPClient(url: url, headers: [:])
        _ = try await client.request("initialize", params: ["protocolVersion": "2025-06-18"], timeout: 2)
        _ = try await client.request("notifications/initialized", timeout: 2, isNotification: true)
        let tools = try await client.request("tools/list", timeout: 2)
        #expect(tools["receivedProtocolVersion"] as? String == version)
        #expect((tools["tools"] as? [[String: Any]])?.count == 1)
    }

    @Test(arguments: [Calendar.Identifier.buddhist, .japanese, .islamic])
    func codexRolloutFoldersUseGregorianDates(_ identifier: Calendar.Identifier) throws {
        let home = TestSandbox.tempDirectory("runtime-calendar")
        let id = "01a0f60a-5864-7073-95fd-0e9249693f2b"
        let folder = home.appending(path: "sessions/2026/10/01")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let rollout = folder.appending(path: "rollout-2026-10-01T00-57-48-\(id).jsonl")
        try #"{"type":"session_meta","payload":{"cwd":"/p/calendar-project"}}"#.write(to: rollout, atomically: true, encoding: .utf8)
        var calendar = Calendar(identifier: identifier)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let created = Date(timeIntervalSince1970: 1_790_834_268)
        // Both a new thread and one resumed months later find the Gregorian creation-day folder.
        for opened in [created, created.addingTimeInterval(173 * 86_400)] {
            let found = ProcessMonitor.findRollout(threadID: id, opened: opened, home: home, calendar: calendar)
            #expect(found?.url == rollout)
            #expect(found?.cwd == "/p/calendar-project")
        }
    }

    private func oldThread(kind: String, held: Bool) throws -> (ProcessMonitor, String) {
        let home = TestSandbox.tempDirectory("runtime-old-held-thread")
        let id = "00000000-0000-4000-8000-000000000001"
        let opened = Date().addingTimeInterval(-7_200)
        let lastWrite = opened.addingTimeInterval(30)
        let locks = home.appending(path: "thread-writer-locks")
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        let lock = locks.appending(path: "\(id).lock")
        try Data().write(to: lock)
        try FileManager.default.setAttributes([.modificationDate: opened], ofItemAtPath: lock.path)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day], from: opened)
        let folder = home.appending(path: String(format: "sessions/%04d/%02d/%02d", parts.year!, parts.month!, parts.day!))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let rollout = folder.appending(path: "rollout-old-\(id).jsonl")
        let records: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": id, "cwd": "/p/long-lived-thread"]],
            ["type": "event_msg", "payload": ["type": kind, "turn_id": "t1",
                                             "started_at": opened.addingTimeInterval(10).timeIntervalSince1970,
                                             "completed_at": lastWrite.timeIntervalSince1970, "duration_ms": 20_000]]
        ]
        var bytes = Data()
        for record in records {
            bytes.append(try JSONSerialization.data(withJSONObject: record))
            bytes.append(0x0A)
        }
        try bytes.write(to: rollout)
        try FileManager.default.setAttributes([.modificationDate: lastWrite], ofItemAtPath: rollout.path)
        let row = ProcessMonitor.PSRow(pid: 777, ppid: 1, cpu: 0, rss: 1024, elapsed: 10_000, args: "codex app-server")
        let monitor = ProcessMonitor(rows: { _ in [row] }, claudeHome: home.appending(path: "no-claude"), codexHome: home,
                                     lockHolders: { _, _ in held ? [id: 777] : [:] })
        return (monitor, id)
    }

    @Test(arguments: ["task_started", "task_complete"])
    func aThreadWithAHeldWriterLockSurvivesAnHourOfSilence(_ kind: String) async throws {
        let (monitor, id) = try oldThread(kind: kind, held: true)
        let snapshot = await monitor.sample(inventory: Inventory(), sessions: SessionIndex())
        let session = try #require(snapshot.liveSessions.first)
        #expect(snapshot.liveSessions.count == 1)
        #expect(session.sessionId == id)
        #expect(session.pid == 777)
        #expect(session.isProcessAlive)
        #expect(session.turn?.phase == (kind == "task_started" ? .working : .ready))
    }

    @Test func anOldAbandonedWriterLockStillDropsOut() async throws {
        let (monitor, _) = try oldThread(kind: "task_started", held: false)
        let snapshot = await monitor.sample(inventory: Inventory(), sessions: SessionIndex())
        #expect(snapshot.liveSessions.isEmpty)
    }
}
