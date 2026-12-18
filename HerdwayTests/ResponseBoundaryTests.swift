import Testing
import Foundation
@testable import Herdway

/// Local HTTP responses only; no configured MCP server or credential is used.
final class ResponseBoundaryEndpoint: URLProtocol, @unchecked Sendable {
    static let host = "mcp.response-boundary.herdway-fixture.invalid"
    static let installed: Void = { URLProtocol.registerClass(ResponseBoundaryEndpoint.self) }()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path.hasPrefix("/bench-") { respondToBench(url); return }
        let isJSON = ["/wrong-json-id", "/json", "/session"].contains(url.path)
        let status = url.path == "/notification-error" ? 500 : url.path == "/notification-ok" ? 202 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": isJSON ? "application/json" : "text/event-stream",
                                                      "Mcp-Session-Id": "fixture-session"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body: String
        switch url.path {
        case "/multiline":
            body = "data: {\"jsonrpc\":\"2.0\",\"id\":1,\n: keep-alive\ndata: \"result\":{\"tools\":[{\"name\":\"café\"}]}}\n\n"
        case "/wrong-json-id": body = #"{"jsonrpc":"2.0","id":99,"result":{"wrong":true}}"#
        case "/wrong-sse-id": body = "data: {\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{\"wrong\":true}}\n\n"
        case "/boolean-id": body = "data: {\"jsonrpc\":\"2.0\",\"id\":true,\"result\":{}}\n\n"
        case "/json": body = #"{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"plain-json"}]}}"#
        case "/session":
            let hasSession = request.value(forHTTPHeaderField: "Mcp-Session-Id") == "fixture-session"
            body = "{\"jsonrpc\":\"2.0\",\"id\":\(hasSession ? 2 : 1),\"result\":{\"sessionAttached\":\(hasSession)}}"
        case "/rpc-error": body = "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"unsupported\"}}\n\n"
        case "/notification-error": body = "server failed"
        case "/notification-ok": body = ""
        default: body = "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"ready\"}]}}\r\n\r\n"
        }
        // Exercise UTF-8 and CRLF split across transport callbacks, not just one complete buffer.
        for byte in body.utf8 { client?.urlProtocol(self, didLoad: Data([byte])) }
        if url.path != "/open-after-reply" { client?.urlProtocolDidFinishLoading(self) }
    }

    override func stopLoading() {}

    private func respondToBench(_ url: URL) {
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
        let method = message["method"] as? String ?? ""
        let notification = method == "notifications/initialized"
        let authorized = url.path != "/bench-bearer" || request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token"
        let status = !authorized ? 401 : notification ? (url.path == "/bench-notification-error" ? 500 : 202) : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if status == 200 {
            let result: [String: Any]
            switch method {
            case "initialize": result = ["protocolVersion": "2025-06-18", "serverInfo": ["name": "fixture", "version": "1"]]
            case "tools/list": result = ["tools": [["name": "tool", "inputSchema": ["type": "object"]]]]
            default: result = [:]
            }
            let reply: [String: Any] = ["jsonrpc": "2.0", "id": message["id"] ?? NSNull(), "result": result]
            client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite struct HTTPResponseBoundaryTests {
    private func client(_ path: String) -> MCPHTTPClient {
        _ = ResponseBoundaryEndpoint.installed
        return MCPHTTPClient(url: URL(string: "http://\(ResponseBoundaryEndpoint.host)\(path)")!, headers: [:])
    }

    @Test(arguments: ["\n", "\r\n", "\r"])
    func multilineDataFieldsFormOneMessage(_ newline: String) throws {
        let body = ["\u{FEFF}event: message", "data: {\"id\":1,", ": ping", "data: \"result\":{\"tools\":[]}}", "", ""].joined(separator: newline)
        let messages = MCPHTTPClient.messages(inEventStream: body)
        #expect(messages.count == 1)
        #expect(messages.first?["id"] as? Int == 1)
        #expect((messages.first?["result"] as? [String: Any])?["tools"] as? [String] == [])
    }

    @Test func anUnterminatedEventIsNotACompleteMessage() {
        #expect(MCPHTTPClient.messages(inEventStream: "data: {\"id\":1}\n").isEmpty)
    }

    @Test func unicodeLineSeparatorsInsideJSONStayInThePayload() {
        let body = "data: {\"id\":1,\"result\":{\"text\":\"one\u{2028}two\"}}\n\n"
        let message = MCPHTTPClient.messages(inEventStream: body).first
        #expect((message?["result"] as? [String: Any])?["text"] as? String == "one\u{2028}two")
    }

    @Test func aMultilineHTTPReplyKeepsItsTools() async throws {
        let result = try await client("/multiline").request("tools/list", timeout: 2)
        #expect((result["tools"] as? [[String: Any]])?.first?["name"] as? String == "café")
    }

    @Test func aCompleteReplyDoesNotWaitForTheConnectionToClose() async throws {
        let result = try await client("/open-after-reply").request("tools/list", timeout: 1)
        #expect((result["tools"] as? [[String: Any]])?.first?["name"] as? String == "ready")
    }

    @Test(arguments: ["/wrong-json-id", "/wrong-sse-id", "/boolean-id"])
    func anUnrelatedResponseCannotCompleteARequest(_ path: String) async {
        await #expect(throws: MCPError.self) { try await client(path).request("tools/list", timeout: 2) }
    }

    @Test func aRejectedNotificationReportsTheHTTPFailure() async {
        await #expect(throws: MCPError.self) {
            try await client("/notification-error").request("notifications/initialized", timeout: 2, isNotification: true)
        }
    }

    @Test func anAcceptedNotificationNeedsNoJSONBody() async throws {
        let result = try await client("/notification-ok").request("notifications/initialized", timeout: 2, isNotification: true)
        #expect(result.isEmpty)
    }

    @Test func aPlainJSONResponseStillWorks() async throws {
        let result = try await client("/json").request("tools/list", timeout: 2)
        #expect((result["tools"] as? [[String: Any]])?.first?["name"] as? String == "plain-json")
    }

    @Test func subsequentRequestsCarryTheSessionID() async throws {
        let client = client("/session")
        _ = try await client.request("initialize", timeout: 2)
        let result = try await client.request("tools/list", timeout: 2)
        #expect(result["sessionAttached"] as? Bool == true)
    }

    @Test func aJSONRPCErrorStillReportsTheServersReason() async {
        do {
            _ = try await client("/rpc-error").request("tools/list", timeout: 2)
            Issue.record("The server returned an error, not a result")
        } catch {
            #expect(String(describing: error).contains("unsupported"))
        }
    }

    @Test func responseIDsKeepTheirNumericType() {
        for literal in ["true", "\"1\"", "1.5", "null"] {
            let message = JSONL.object(Data("{\"id\":\(literal),\"result\":{}}".utf8))!
            #expect(JSONRPC.responseID(message) == nil)
        }
        #expect(JSONRPC.responseID(["id": 1, "result": [:]]) == 1)
        #expect(JSONRPC.responseID(["id": 1, "method": "ping"]) == nil)
    }

    private func server(_ path: String, bearer: Bool = false) -> MCPServerRecord {
        _ = ResponseBoundaryEndpoint.installed
        var fields: [String: TOMLValue] = ["url": .string("http://\(ResponseBoundaryEndpoint.host)\(path)")]
        if bearer {
            fields["bearer_token_env_var"] = .string("HERDWAY_FIXTURE_TOKEN")
            fields["env"] = .table(["HERDWAY_FIXTURE_TOKEN": .string("fixture-token")])
        }
        return MCPScanner.record(name: "fixture", fields: MCPFields(toml: fields), agent: .codex,
                                 scope: .user, projectPath: nil, pluginId: nil, sourceFile: "/fixture/config.toml",
                                 enabled: true, enabledReason: nil)
    }

    @Test func bearerTokenConfigurationAuthenticatesTheBench() async {
        let result = await MCPBench.run(server("/bench-bearer", bearer: true), timeout: 2)
        #expect(result.ok, "\(result.error ?? "no error")")
        #expect(result.toolCount == 1)
    }

    @Test func aRejectedInitializationNotificationFailsTheBench() async {
        let result = await MCPBench.run(server("/bench-notification-error"), timeout: 2)
        #expect(!result.ok)
        #expect(result.error?.contains("HTTP 500") == true)
    }
}

@Suite(.sandboxedWrites)
struct JSONLTailBoundaryTests {
    @Test func aCounterAtTheTailBoundaryStillSuppliesLiveContext() throws {
        let file = TestSandbox.tempDirectory("live-tail-boundary").appending(path: "events.jsonl")
        let counter = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"input_tokens\":15000}}}}\n"
        try Data(("{\"type\":\"session_meta\"}\n" + counter).utf8).write(to: file)
        #expect(CodexSessions.liveContext(rollout: file, bytes: counter.utf8.count)?.tokens == 15_000)
    }

    @Test func cachedRecordsFromTheOldTailReaderAreReindexed() async throws {
        let dir = TestSandbox.tempDirectory("old-tail-cache")
        let old = dir.appending(path: "sessions-v15.json")
        try JSONEncoder().encode(SessionIndex()).write(to: old)
        let cached = await TestSandbox.sessionIndexer(cacheDirectory: dir).loadCache()
        #expect(cached == nil)
        #expect(!FS.exists(old))
    }

    @Test func aTailStartingAtARecordBoundaryKeepsThatRecord() throws {
        let file = TestSandbox.tempDirectory("jsonl-boundary").appending(path: "events.jsonl")
        let first = "{\"id\":1}\n", last = "{\"id\":2}\n"
        try Data((first + last).utf8).write(to: file)
        let tail = try #require(JSONL.tail(of: file, bytes: last.utf8.count))
        #expect(JSONL.lines(in: tail).compactMap { JSONL.object($0)?["id"] as? Int } == [2])
    }

    @Test func aTailContainingOnlyARecordFragmentReturnsNoRecords() throws {
        let file = TestSandbox.tempDirectory("jsonl-fragment").appending(path: "events.jsonl")
        try Data("{\"id\":1}\n{\"id\":2}".utf8).write(to: file)
        let tail = try #require(JSONL.tail(of: file, bytes: 3))
        #expect(JSONL.lines(in: tail).isEmpty)
    }

    @Test func aPartialFirstRecordIsDroppedButLaterRecordsRemain() throws {
        let file = TestSandbox.tempDirectory("jsonl-partial").appending(path: "events.jsonl")
        let text = "{\"id\":1}\n{\"id\":2}\n{\"id\":3}"
        try Data(text.utf8).write(to: file)
        let tail = try #require(JSONL.tail(of: file, bytes: text.utf8.count - 3))
        #expect(JSONL.lines(in: tail).compactMap { JSONL.object($0)?["id"] as? Int } == [2, 3])
        #expect(JSONL.tail(of: file, bytes: 0)?.isEmpty == true)
        #expect(JSONL.tail(of: file, bytes: text.utf8.count) == Data(text.utf8))
    }
}
