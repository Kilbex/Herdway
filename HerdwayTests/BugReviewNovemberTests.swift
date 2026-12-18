import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Herdway

/// A local protocol fixture withholds Herdway's reply until Herdway answers the server's own request.
/// No socket, installed server, credentials or model is involved.
private final class NovemberMCPRequestEndpoint: URLProtocol, @unchecked Sendable {
    static let host = "mcp.november-review.herdway-fixture.invalid"
    static let installed: Void = { URLProtocol.registerClass(NovemberMCPRequestEndpoint.self) }()
    private struct Exchange {
        let stream: NovemberMCPRequestEndpoint
        var requestID: Int?
    }
    private static let lock = NSLock()
    private nonisolated(unsafe) static var exchanges: [String: Exchange] = [:]

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var key: String { request.url!.pathComponents[2] }
    private var kind: String { request.url!.pathComponents[1] }
    private func response(_ status: Int, type: String) {
        var headers = ["Content-Type": type]
        if type == "text/event-stream", request.httpMethod == "POST" { headers["Mcp-Session-Id"] = "fixture-session" }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                                           headerFields: headers)!, cacheStoragePolicy: .notAllowed)
    }
    private func event(_ message: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: message)
        client?.urlProtocol(self, didLoad: Data("data: ".utf8) + data + Data("\n\n".utf8))
    }
    static func serverRequest(_ kind: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": kind == "ping-number" ? 1 : "keepalive",
         "method": kind == "unsupported" ? "sampling/createMessage" : "ping"]
    }
    private func body() -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let input = request.httpBodyStream {
            input.open(); defer { input.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = input.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        return JSONL.object(data) ?? [:]
    }
    override func startLoading() {
        if request.httpMethod == "GET" {
            response(200, type: "text/event-stream")
            Self.lock.withLock { Self.exchanges[key] = Exchange(stream: self) }
            let endpoint = request.url!.deletingLastPathComponent().appendingPathComponent("messages").path
            client?.urlProtocol(self, didLoad: Data("event: endpoint\ndata: \(endpoint)\n\n".utf8))
            return
        }
        let message = body()
        if message["method"] == nil, JSONRPC.responseID(message) != nil || message["id"] is String {
            response(202, type: "application/json")
            client?.urlProtocolDidFinishLoading(self)
            let exchange = Self.lock.withLock { Self.exchanges[key] }
            if let exchange, let original = exchange.requestID {
                exchange.stream.event(["jsonrpc": "2.0", "id": original, "result": ["clientReply": message,
                    "receivedSessionID": request.value(forHTTPHeaderField: "Mcp-Session-Id") ?? "",
                    "receivedAuthorization": request.value(forHTTPHeaderField: "Authorization") ?? ""]])
                if exchange.stream.request.httpMethod != "GET" { exchange.stream.client?.urlProtocolDidFinishLoading(exchange.stream) }
            }
        } else {
            let id = message["id"] as? Int ?? 1
            if request.url!.lastPathComponent == "http" {
                response(200, type: "text/event-stream")
                Self.lock.withLock { Self.exchanges[key] = Exchange(stream: self, requestID: id) }
                event(Self.serverRequest(kind))
            } else {
                response(202, type: "application/json")
                client?.urlProtocolDidFinishLoading(self)
                let stream = Self.lock.withLock { () -> NovemberMCPRequestEndpoint? in
                    Self.exchanges[key]?.requestID = id
                    return Self.exchanges[key]?.stream
                }
                stream?.event(Self.serverRequest(kind))
            }
        }
    }
    override func stopLoading() {
        Self.lock.withLock {
            if Self.exchanges[key]?.stream === self { Self.exchanges.removeValue(forKey: key) }
        }
    }
}

@Suite(.sandboxedWrites)
struct BugReviewNovemberMCPTests {
    @Test func notificationsRepliesAndMalformedIDsDoNotGetServerReplies() {
        #expect(JSONRPC.serverReply(["jsonrpc": "2.0", "method": "ping"]) == nil)
        #expect(JSONRPC.serverReply(["jsonrpc": "2.0", "id": 1, "result": [:]]) == nil)
        for id: Any in [NSNull(), true, 1.5, ["nested": 1]] {
            #expect(JSONRPC.serverReply(["jsonrpc": "2.0", "id": id, "method": "ping"]) == nil)
        }
    }

    private func check(_ result: [String: Any], kind: String) throws {
        let reply = try #require(result["clientReply"] as? [String: Any])
        let expected = NovemberMCPRequestEndpoint.serverRequest(kind)
        #expect((reply["id"] as? String) == (expected["id"] as? String))
        #expect((reply["id"] as? Int) == (expected["id"] as? Int))
        #expect(reply["method"] == nil)
        if kind == "unsupported" {
            #expect((reply["error"] as? [String: Any])?["code"] as? Int == -32601)
        } else {
            #expect((reply["result"] as? [String: Any])?.isEmpty == true)
            #expect(reply["error"] == nil)
        }
    }

    @Test(arguments: ["ping-number", "ping-string", "unsupported"])
    func stdioAnswersServerRequestsBeforeWaitingForItsOwnReply(_ kind: String) async throws {
        let script = TestSandbox.tempDirectory("mcp-ping").appending(path: "server.sh")
        try #"""
        IFS= read -r request || exit
        printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}'
        printf '%s\n' "$1"
        IFS= read -r reply || exit
        printf '{"jsonrpc":"2.0","id":1,"result":{"clientReply":%s}}\n' "$reply"
        """#.write(to: script, atomically: true, encoding: .utf8)
        let message = String(decoding: try JSONSerialization.data(withJSONObject: NovemberMCPRequestEndpoint.serverRequest(kind)), as: UTF8.self)
        let client = MCPStdioClient(executable: "/bin/sh", args: [script.path, message], env: [:], cwd: nil)
        try client.start(); defer { client.stop() }
        try check(try await client.request("initialize", timeout: 1), kind: kind)
    }

    @Test(arguments: ["ping-number", "ping-string", "unsupported"], ["http", "sse"])
    func remoteTransportsAnswerServerRequests(_ kind: String, _ transport: String) async throws {
        _ = NovemberMCPRequestEndpoint.installed
        let url = URL(string: "http://\(NovemberMCPRequestEndpoint.host)/\(kind)/\(UUID().uuidString)/\(transport)")!
        if transport == "sse" {
            let client = MCPSSEClient(url: url, headers: ["Authorization": "Bearer fixture"])
            defer { client.close() }
            let result = try await client.request("initialize", timeout: 2)
            try check(result, kind: kind)
            #expect(result["receivedAuthorization"] as? String == "Bearer fixture")
        } else {
            let client = MCPHTTPClient(url: url, headers: ["Authorization": "Bearer fixture"])
            let result = try await client.request("initialize", timeout: 2)
            try check(result, kind: kind)
            #expect(result["receivedSessionID"] as? String == "fixture-session")
            #expect(result["receivedAuthorization"] as? String == "Bearer fixture")
        }
    }
}

@Suite(.sandboxedWrites, .serialized)
struct BugReviewNovemberWatcherTests {
    @Test func anIncompleteScopeReadKeepsTheExistingWatcher() throws {
        let base = TestSandbox.tempDirectory("watch-scope-read-failure")
        let home = base.appending(path: "agent"), target = base.appending(path: "shared")
        try FileManager.default.createDirectory(at: home.appending(path: "skills"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appending(path: "skills/shared"), withDestinationURL: target)
        let watcher = DirectoryWatcher(paths: [home.path]) {}
        GuardedIO.state.beginScan()
        defer { GuardedIO.state.endScan() }
        for i in 0..<GuardedIO.timeoutBudget {
            GuardedIO.state.record(.init(path: "fixture-blocked-\(i)", seconds: 2, outcome: .timedOut(after: 2)))
        }
        #expect(watcher.covers(paths: [home.path], contentDirectories: []), "An unreadable scope is not evidence that its linked watches disappeared")
        #expect(watcher.isRelevant([target.appending(path: "SKILL.md").path]))
        GuardedIO.state.endScan()
        #expect(watcher.covers(paths: [home.path], contentDirectories: []))
    }

    @Test(arguments: ["home", "skill", "notes"])
    func retargetingALinkRequiresANewPhysicalWatchScope(_ kind: String) throws {
        let base = TestSandbox.tempDirectory("watch-retarget")
        let home = base.appending(path: "agent"), first = base.appending(path: "first"), second = base.appending(path: "second")
        for folder in [home.appending(path: "skills"), first, second] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let link = kind == "skill" ? home.appending(path: "skills/shared") : base.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
        let paths = [kind == "skill" ? home.path : link.path]
        let content = kind == "notes" ? [link.path] : []
        let file = kind == "home" ? "skills/example/SKILL.md" : "SKILL.md"
        let watcher = DirectoryWatcher(paths: paths, contentDirectories: content) {}
        #expect(watcher.covers(paths: paths, contentDirectories: content))
        #expect(watcher.isRelevant([first.appending(path: file).path]))
        #expect(!watcher.isRelevant([second.appending(path: file).path]))
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: second)
        #expect(!watcher.covers(paths: paths, contentDirectories: content), "The logical paths stayed the same, but FSEvents still watches the former target")
        let replacement = DirectoryWatcher(paths: paths, contentDirectories: content) {}
        #expect(replacement.covers(paths: paths, contentDirectories: content))
        #expect(replacement.isRelevant([second.appending(path: file).path]))
        #expect(!replacement.isRelevant([first.appending(path: file).path]))
    }
}

@MainActor private final class NovemberMemorySession: ObservableObject {
    @Published var record: SessionRecord
    init(_ record: SessionRecord) { self.record = record }
}

private struct NovemberMemoryInspector: View {
    @ObservedObject var state: NovemberMemorySession
    let client: ProjectMemoryClient
    var body: some View { Form { SessionMemoryView(session: state.record, client: client) }.padding() }
}

@Suite(.sandboxedWrites, .serialized)
struct BugReviewNovemberMemoryUITests {
    @MainActor @Test func anOpenInspectorReadsNewCallsAndKeepsTheOwnersDraft() async throws {
        let directory = TestSandbox.tempDirectory("memory-inspector-refresh")
        let client = ProjectMemoryClient(home: directory.appending(path: "home"))
        let transcript = directory.appending(path: "session.jsonl")
        func line(_ id: String, query: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["type": "assistant", "entrypoint": "cli", "message": [
                "content": [["type": "tool_use", "id": id, "name": "mcp__memopier__recall", "input": ["query": query]]]]]) + Data([0x0A])
        }
        let first = "SYNTHETIC_FIRST_QUERY", second = "SYNTHETIC_SECOND_QUERY"
        try line("call-one", query: first).write(to: transcript)
        var record = MemoryWorkflowTests().record("live-inspector", path: directory.path, agent: .claude, surface: .claudeTerminal)
        record.transcriptPath = transcript.path
        record.memoryCalls = [MemoryCall(id: "call-one", tool: "recall", at: record.startedAt)]
        let state = NovemberMemorySession(record)
        let (window, view) = MemoryReviewUITests().host(NovemberMemoryInspector(state: state, client: client), width: 1040)
        defer { window.close(); window.contentViewController = nil }
        func waitFor(_ text: String) async throws {
            for _ in 0..<200 {
                view.layoutSubtreeIfNeeded()
                if AXTree.words(in: view).contains(text) { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("The open inspector did not display \(text)")
        }
        try await waitFor(first)
        let feedback = try #require(AXTree.controls(in: view).first {
            $0.role == "AXDisclosureTriangle" && $0.words.contains("Optional recall feedback")
        }?.words.first)
        try #require(AXTree.press(feedback, in: view))
        try await waitFor("Helped")
        let field = AXTree.with {
            func find(_ element: AnyObject, depth: Int = 0) -> AnyObject? {
                guard depth < 80 else { return nil }
                if (element.accessibilityRole?() ?? nil) == .textField { return element }
                for child in (element.accessibilityChildren?() ?? nil) ?? [] {
                    if let field = find(child as AnyObject, depth: depth + 1) { return field }
                }
                return nil
            }
            return find(view)
        }
        try #require(field != nil)
        AXTree.with { field?.setAccessibilityFocused?(true) }
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText("Owner draft", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        window.makeFirstResponder(nil)
        try (line("call-one", query: first) + line("call-two", query: second)).write(to: transcript)
        record.memoryCalls?[0].outcome = "strong"
        record.memoryCalls?[0].strongCount = 2
        record.memoryCalls?.append(MemoryCall(id: "call-two", tool: "recall", at: Date(), outcome: "none"))
        state.record = record
        try await waitFor(second)
        #expect(AXTree.words(in: view).contains("2 clear matches, 0 weak"))
        #expect(AXTree.words(in: view).contains("Owner draft"))
    }
}
