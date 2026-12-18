import Testing
import Foundation
@testable import Herdway

/// A legacy HTTP+SSE MCP server (2024-11-05) answered in-process; no configured server, credential or network.
///
/// A GET opens a stream that names `/messages/?session_id=…` as its endpoint and stays open. Each POST there is
/// answered `202 Accepted`, and its reply goes out on the GET's stream — before the 202, preceded by a server
/// `ping` that reuses the request's id and a notification, with the JSON split over two `data:` lines.
final class LegacySSEEndpoint: URLProtocol, @unchecked Sendable {
    static let host = "mcp.legacy-sse.herdway-fixture.invalid"
    static let installed: Void = { URLProtocol.registerClass(LegacySSEEndpoint.self) }()
    private static let lock = NSLock()
    nonisolated(unsafe) private static var streams: [String: LegacySSEEndpoint] = [:]
    nonisolated(unsafe) private static var received: [String: [[String: Any]]] = [:]
    nonisolated(unsafe) private static var stoppedTags: Set<String> = []

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var thread: Thread?
    private var session: String?
    private var tag: String?

    static func messages(forTag tag: String) -> [[String: Any]] { lock.withLock { received[tag] ?? [] } }
    static func wasStopped(_ tag: String) -> Bool { lock.withLock { stoppedTags.contains(tag) } }

    override func startLoading() {
        guard let url = request.url else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        tag = query.first { $0.name == "tag" }?.value
        if request.httpMethod == "POST" { answerPost(url, session: query.first { $0.name == "session_id" }?.value); return }
        if url.path == "/sse-405" {
            respond(url, status: 405, type: "text/plain")
            client?.urlProtocol(self, didLoad: Data("Method Not Allowed".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        thread = Thread.current
        let session = UUID().uuidString
        self.session = session
        Self.lock.withLock { Self.streams[session] = self }
        respond(url, status: 200, type: "text/event-stream")
        let tagQuery = tag.map { "&tag=\($0)" } ?? ""
        let endpoint: String
        switch url.path {
        case "/sse-foreign": endpoint = "http://elsewhere.herdway-fixture.invalid/messages/?session_id=\(session)"
        case "/sse-silent": endpoint = ""
        default: endpoint = "/messages/?session_id=\(session)\(tagQuery)"
        }
        var opening = ": stream open\r\n\r\n"
        if !endpoint.isEmpty { opening += "event: endpoint\r\ndata: \(endpoint)\r\n\r\n" }
        // Byte by byte, so CRLF pairs and events straddle deliveries.
        for byte in opening.utf8 { client?.urlProtocol(self, didLoad: Data([byte])) }
    }

    override func stopLoading() {
        Self.lock.withLock {
            if let session { Self.streams[session] = nil }
            if let tag, request.httpMethod != "POST" { Self.stoppedTags.insert(tag) }
        }
    }

    @objc private func emit(_ data: NSData) { client?.urlProtocol(self, didLoad: data as Data) }

    private func respond(_ url: URL, status: Int, type: String) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    private func answerPost(_ url: URL, session: String?) {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        let message = JSONL.object(body) ?? [:]
        guard let session, let stream = Self.lock.withLock({ Self.streams[session] }), let thread = stream.thread else {
            respond(url, status: 404, type: "text/plain")
            client?.urlProtocol(self, didLoad: Data("Could not find session".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if let tag { Self.lock.withLock { Self.received[tag, default: []].append(message) } }
        if let id = message["id"] as? Int {
            let method = message["method"] as? String ?? ""
            var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
            switch method {
            case "initialize": reply["result"] = ["protocolVersion": "2024-11-05", "capabilities": ["tools": [:]], "serverInfo": ["name": "legacy", "version": "0.1"]]
            case "tools/list": reply["result"] = ["tools": [["name": "echo", "description": "Echo", "inputSchema": ["type": "object"]]]]
            case "resources/list": reply["result"] = ["resources": [["uri": "file:///a", "name": "a"]]]
            default: reply["error"] = ["code": -32601, "message": "Method not found"]
            }
            let json = String(decoding: try! JSONSerialization.data(withJSONObject: reply), as: UTF8.self)
            // Split after the first comma: two data fields joined with "\n" are still one JSON document.
            let comma = json.firstIndex(of: ",")!
            let events = "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"ping\"}\r\n\r\n"
                + ": keep-alive\r\n"
                + "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{}}\r\n\r\n"
                + "event: message\r\ndata: \(json[...comma])\r\ndata: \(json[json.index(after: comma)...])\r\n\r\n"
            stream.perform(#selector(emit(_:)), on: thread, with: Data(events.utf8) as NSData, waitUntilDone: false, modes: [RunLoop.Mode.common.rawValue])
        }
        respond(url, status: 202, type: "text/plain")
        client?.urlProtocol(self, didLoad: Data("Accepted".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite struct LegacySSEFramingTests {
    @Test(arguments: ["\n", "\r\n", "\r"])
    func eventsCarryTheirTypeAndJoinedData(_ nl: String) {
        let body = ["\u{FEFF}: comment", "event: endpoint", "data: /messages/?session_id=1", "",
                    "id: 7", "retry: 1000", "data:{\"a\":1,", "data", "data: \"b\":2}", "",
                    "event: ignored-without-data", "",
                    "event:message", "data: x", "", "data: unterminated"].joined(separator: nl)
        let events = ServerSentEventDecoder.events(in: body)
        #expect(events == [
            ServerSentEvent(event: "endpoint", data: "/messages/?session_id=1"),
            ServerSentEvent(event: "message", data: "{\"a\":1,\n\n\"b\":2}"),
            ServerSentEvent(event: "message", data: "x"),
        ])
    }

    @Test func theEventTypeDoesNotCarryIntoTheNextEvent() {
        let events = ServerSentEventDecoder.events(in: "event: endpoint\ndata: /a\n\ndata: {}\n\n")
        #expect(events.map(\.event) == ["endpoint", "message"])
    }

    @Test func onlyOneSpaceAfterTheColonIsDropped() {
        #expect(ServerSentEventDecoder.events(in: "data:  two\n\n").first?.data == " two")
    }

    @Test(arguments: [
        ("/messages/?session_id=abc", "http://localhost:8000/sse", "http://localhost:8000/messages/?session_id=abc"),
        ("messages?session_id=abc", "http://localhost:8000/mcp/sse", "http://localhost:8000/mcp/messages?session_id=abc"),
        ("  /m?s=1\n", "https://Example.com/sse", "https://Example.com/m?s=1"),
        ("https://example.com:443/m", "https://example.com/sse", "https://example.com:443/m"),
        ("http://127.0.0.1:9000/message?x=1", "http://127.0.0.1:9000/sse", "http://127.0.0.1:9000/message?x=1"),
    ])
    func theEndpointResolvesAgainstTheStream(_ data: String, _ stream: String, _ expected: String) throws {
        #expect(try MCPSSEClient.endpointURL(data, stream: URL(string: stream)!).absoluteString == expected)
    }

    @Test(arguments: [
        "http://attacker.example/messages?session_id=abc",
        "http://localhost:9999/messages",
        "https://localhost:8000/messages",
        "//attacker.example/messages",
        "",
        "   ",
        "ftp://localhost:8000/messages",
    ])
    func anEndpointOffTheStreamsOriginIsRefused(_ data: String) {
        #expect(throws: MCPError.self) { try MCPSSEClient.endpointURL(data, stream: URL(string: "http://localhost:8000/sse")!) }
    }

    @Test func onlyAReplyToOurRequestIsMatched() throws {
        func event(_ json: String, _ type: String = "message") -> ServerSentEvent { ServerSentEvent(event: type, data: json) }
        let reply = try #require(MCPSSEClient.reply(in: event(#"{"jsonrpc":"2.0","id":3,"result":{"tools":[]}}"#)))
        #expect(reply.id == 3)
        #expect(try reply.result.get().value["tools"] as? [Any] != nil)

        let failure = try #require(MCPSSEClient.reply(in: event(#"{"jsonrpc":"2.0","id":4,"error":{"code":-32601,"message":"Method not found"}}"#)))
        #expect(failure.id == 4)
        #expect(throws: MCPError.self) { try failure.result.get() }

        // The server's own request reuses our id; a notification has none; other ids are not ours to match.
        #expect(MCPSSEClient.reply(in: event(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#)) == nil)
        #expect(MCPSSEClient.reply(in: event(#"{"jsonrpc":"2.0","method":"notifications/progress","params":{}}"#)) == nil)
        #expect(MCPSSEClient.reply(in: event(#"{"jsonrpc":"2.0","id":true,"result":{}}"#)) == nil)
        #expect(MCPSSEClient.reply(in: event(#"{"jsonrpc":"2.0","id":"3","result":{}}"#)) == nil)
        #expect(MCPSSEClient.reply(in: event(#"{"jsonrpc":"2.0","id":3,"result":{}}"#, "endpoint")) == nil)
        #expect(MCPSSEClient.reply(in: event("not json")) == nil)
    }
}

@Suite struct LegacySSEBenchTests {
    private func server(_ path: String, tag: String, agent: AgentKind = .claude) -> MCPServerRecord {
        _ = LegacySSEEndpoint.installed
        let url = "http://\(LegacySSEEndpoint.host)\(path)?tag=\(tag)"
        let json: [String: Any] = ["type": "sse", "url": url]
        return MCPScanner.record(name: "legacy", fields: MCPFields(json: json), agent: agent, scope: .user, projectPath: nil,
                                 pluginId: nil, sourceFile: "/fixture/settings.json", enabled: true, enabledReason: nil)
    }

    private func streamClosed(_ tag: String) async -> Bool {
        for _ in 0..<40 {
            if LegacySSEEndpoint.wasStopped(tag) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    @Test(arguments: [AgentKind.claude])
    func aLegacySSEServerBenchesOverItsStream(_ agent: AgentKind) async {
        let tag = UUID().uuidString
        let record = server("/sse", tag: tag, agent: agent)
        #expect(record.transport == .sse)
        let result = await MCPBench.run(record, timeout: 3)
        #expect(result.ok, "\(result.error ?? "no error")")
        #expect(result.serverName == "legacy")
        #expect(result.protocolVersion == "2024-11-05")
        #expect(result.toolCount == 1)
        #expect(result.tools.first?.name == "echo")
        #expect(result.resourceCount == 1)
        #expect(result.promptCount == 0)
        let sent = LegacySSEEndpoint.messages(forTag: tag)
        #expect(sent.compactMap { $0["method"] as? String } == ["initialize", "notifications/initialized", "tools/list", "resources/list", "prompts/list"])
        let initialized = sent.first { $0["method"] as? String == "notifications/initialized" }
        #expect(initialized != nil && initialized?["id"] == nil)
        #expect(await streamClosed(tag), "the event stream was left open")
    }

    @Test func aStreamThatNeverNamesAnEndpointTimesOutAndIsClosed() async {
        let tag = UUID().uuidString
        let result = await MCPBench.run(server("/sse-silent", tag: tag), timeout: 1)
        #expect(!result.ok)
        #expect(result.error?.contains("timed out") == true)
        #expect(result.error?.contains("endpoint") == true)
        #expect(await streamClosed(tag), "the event stream was left open")
    }

    @Test func anEndpointOnAnotherOriginFailsTheBench() async {
        let tag = UUID().uuidString
        let result = await MCPBench.run(server("/sse-foreign", tag: tag), timeout: 2)
        #expect(!result.ok)
        #expect(result.error?.contains("another origin") == true, "\(result.error ?? "")")
        #expect(await streamClosed(tag), "the event stream was left open")
    }

    @Test func aRefusedStreamReportsTheHTTPStatus() async {
        let result = await MCPBench.run(server("/sse-405", tag: UUID().uuidString), timeout: 2)
        #expect(!result.ok)
        #expect(result.error?.contains("HTTP 405") == true, "\(result.error ?? "")")
        #expect(result.error?.contains("Streamable HTTP") == true)
    }
}
