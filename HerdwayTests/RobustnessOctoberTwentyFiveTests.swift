import Foundation
import AppKit
import SwiftUI
import Testing
@testable import Herdway

/// Owned in-process endpoints: a redirect must not forward a configured custom credential header.
final class MCPRedirectFixture: URLProtocol, @unchecked Sendable {
    static let host = "mcp.redirect.herdway-fixture.invalid"
    static let otherHost = "other.mcp.redirect.herdway-fixture.invalid"
    static let installed: Void = { URLProtocol.registerClass(MCPRedirectFixture.self) }()
    override class func canInit(with request: URLRequest) -> Bool {
        [host, otherHost].contains(request.url?.host ?? "")
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        if ["/cross", "/same", "/stream-cross", "/stream-same"].contains(url.path) {
            var next = request
            let host = url.path.hasSuffix("cross") ? Self.otherHost : Self.host
            let path = url.path.hasPrefix("/stream-") ? "/stream" : "/reply"
            next.url = URL(string: "https://\(host)\(path)")!
            let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": next.url!.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            // If the task refuses the redirect, the original response still needs its headers and EOF.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if request.httpMethod == "GET" {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let endpoint = url.path == "/sse-post-cross" ? "/cross" : url.path == "/sse-post-same" ? "/same" : "/reply"
            client?.urlProtocol(self, didLoad: Data("event: endpoint\ndata: \(endpoint)\n\n".utf8))
            return // The client owns closing this stream, just as with the legacy transport.
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let carried = request.value(forHTTPHeaderField: "X-Fixture-Credential") == "fixture-only"
        client?.urlProtocol(self, didLoad: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"carried\":\(carried)}}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite struct MCPRedirectRobustnessTests {
    @Test func aRedirectCannotCarryConfiguredHeadersToAnotherOrigin() async throws {
        _ = MCPRedirectFixture.installed
        let client = MCPHTTPClient(url: URL(string: "https://\(MCPRedirectFixture.host)/cross")!,
                                   headers: ["X-Fixture-Credential": "fixture-only"])
        do {
            let result = try await client.request("initialize", timeout: 3)
            Issue.record("A cross-origin redirect was followed; custom credential reached it: \(result["carried"] ?? false)")
        } catch let error as MCPError {
            #expect(error.description.contains("redirect") || error.description.contains("307"))
        }
    }

    @Test func sameOriginRedirectsStillWork() async throws {
        _ = MCPRedirectFixture.installed
        let client = MCPHTTPClient(url: URL(string: "https://\(MCPRedirectFixture.host)/same")!,
                                   headers: ["X-Fixture-Credential": "fixture-only"])
        let result = try await client.request("initialize", timeout: 3)
        #expect(result["carried"] as? Bool == true)
    }

    @Test(arguments: ["/stream-cross", "/sse-post-cross"])
    func legacyStreamAndPostRedirectsCannotCarryCredentialsElsewhere(_ path: String) async throws {
        _ = MCPRedirectFixture.installed
        let client = MCPSSEClient(url: URL(string: "https://\(MCPRedirectFixture.host)\(path)")!,
                                  headers: ["X-Fixture-Credential": "fixture-only"])
        defer { client.close() }
        do {
            _ = try await client.request("initialize", timeout: 3)
            Issue.record("A cross-origin SSE redirect was followed")
        } catch let error as MCPError {
            #expect(error.description.contains("redirect"))
        }
    }

    @Test(arguments: ["/stream-same", "/sse-post-same"])
    func legacyStreamAndPostSameOriginRedirectsStillWork(_ path: String) async throws {
        _ = MCPRedirectFixture.installed
        let client = MCPSSEClient(url: URL(string: "https://\(MCPRedirectFixture.host)\(path)")!,
                                  headers: ["X-Fixture-Credential": "fixture-only"])
        defer { client.close() }
        let result = try await client.request("initialize", timeout: 3)
        #expect(result["carried"] as? Bool == true)
    }

    @Test(arguments: [
        ("https://example.com/mcp", "https://EXAMPLE.com:443/mcp/", true),
        ("http://example.com/sse", "https://example.com/sse/", true),
        ("http://example.com:80/sse", "https://example.com:443/sse/", true),
        ("http://localhost:8000/sse", "http://localhost:8000/sse/", true),
        ("https://example.com/sse", "http://example.com/sse", false),
        ("https://example.com/sse", "https://other.example.com/sse", false),
        ("http://localhost:8000/sse", "http://localhost:9000/sse", false),
        ("https://example.com/sse", "https://example.com:444/sse", false),
        ("http://localhost:8000/sse", "https://localhost:8000/sse", false),
        ("https://example.com/sse", "https://user:password@example.com/sse", false),
        ("https://example.com/sse", "file:///tmp/fixture", false),
    ])
    func everyRedirectHopKeepsItsOriginOrUpgradesToHTTPS(_ source: String, _ destination: String, _ allowed: Bool) {
        #expect(MCPRedirectPolicy.allows(from: URL(string: source)!, to: URL(string: destination)!) == allowed)
    }
}

@Suite struct RunTreeRobustnessTests {
    private func record(_ id: String, parent: String? = nil, tokens: Int = 10, project: String = "/work/project") -> SessionRecord {
        ActivityFixtures.record(id, at: Date(timeIntervalSince1970: 1_790_000_000), tokens: tokens, project: project, parent: parent)
    }

    @Test(arguments: [false, true])
    func cyclicParentsNeverChargeTheirOwnUsageAsDescendantUsage(_ reverse: Bool) {
        let records = [record("a", parent: "b", tokens: 100), record("b", parent: "a", tokens: 200),
                       record("child", parent: "a", tokens: 7)]
        let rolled = SessionIndexer.rollUpChildren(reverse ? Array(records.reversed()) : records)
        #expect(rolled.first { $0.sessionId == "a" }?.childUsage.total == 7)
        #expect(rolled.first { $0.sessionId == "a" }?.childCount == 1)
        #expect(rolled.first { $0.sessionId == "b" }?.childUsage.total == 0)
        #expect(rolled.first { $0.sessionId == "b" }?.childCount == 0)
        let groups = RunTree.groups(records)
        #expect(groups.first { $0.root.sessionId == "a" }?.descendants.map(\.sessionId) == ["child"])
        #expect(groups.reduce(0) { $0 + $1.tokens } == 307)
        #expect(groups.count == 2)
    }

    @Test func selfParentIsNotItsOwnChild() {
        let rolled = SessionIndexer.rollUpChildren([record("self", parent: "self", tokens: 12)])
        #expect(rolled.first?.childCount == 0)
        #expect(rolled.first?.usageWithChildren.total == 12)
    }

    @Test func orphanRootPassesItsProjectToDescendants() {
        let root = record("orphan", parent: "outside-window")
        let child = record("child", parent: "orphan", project: "")
        let rolled = SessionIndexer.rollUpChildren([child, root])
        #expect(rolled.first { $0.sessionId == "child" }?.associatedProjectPath == root.projectPath)
        #expect(rolled.first { $0.sessionId == "child" }?.projectPath == "")
        #expect(SessionIndexer.rollUpChildren(rolled) == rolled)
    }

    @Test func repeatedIdentitiesContributeOnlyOnceToGroups() {
        let root = record("root", tokens: 100)
        let child = record("child", parent: "root", tokens: 7)
        let groups = RunTree.groups([root, root, child, child])
        #expect(groups.count == 1)
        #expect(groups.first?.tokens == 107)
        #expect(groups.first?.count == 1)
    }

    @Test func deeplyNestedRunsUseABoundedStack() async {
        let records = (0..<3000).map { record("r\($0)", parent: $0 == 0 ? nil : "r\($0 - 1)", tokens: 1) }
        let rolled = await Task.detached { SessionIndexer.rollUpChildren(records) }.value
        #expect(rolled.first?.childCount == 2999)
        #expect(rolled.first?.usageWithChildren.total == 3000)
        #expect(rolled.last?.childCount == 0)
    }
}

@Suite(.sandboxedWrites) struct UndoPreflightRobustnessTests {
    @Test func forcedConflictCannotHideAMissingFolderUntilAfterAnotherFileIsRestored() throws {
        let root = TestSandbox.tempDirectory("undo-all-destinations")
        let conflict = root.appending(path: "conflict.json")
        let missing = root.appending(path: "moved/settings.json")
        let untouched = root.appending(path: "untouched.json")
        try FileManager.default.createDirectory(at: missing.deletingLastPathComponent(), withIntermediateDirectories: true)
        let before = Data("{\"before\":true}".utf8)
        let after = Data("{\"after\":true}".utf8)
        for path in [conflict, missing, untouched] { try before.write(to: path) }
        let recorder = WriteRecorder()
        try WriteJournal.$recorder.withValue(recorder) {
            for path in [conflict, missing, untouched] { try AtomicWriter.write(after, to: path) }
        }
        let record = FixRecord(id: UUID().uuidString, appliedAt: Date(), fixID: "preflight", fixLabel: "Change settings",
                               findingID: nil, findingTitle: nil, agent: .claude, writes: recorder.recorded,
                               metrics: [], before: [], after: [])
        try Data("{\"later\":true}".utf8).write(to: conflict)
        try FileManager.default.moveItem(at: missing.deletingLastPathComponent(), to: root.appending(path: "renamed"))
        #expect(throws: UndoExecutor.Refusal.self) { try UndoExecutor.undo(record, force: true) }
        #expect(try Data(contentsOf: untouched) == after)
        #expect(!FS.exists(missing.deletingLastPathComponent()))
    }
}

@Suite(.sandboxedWrites) struct LiveReadRobustnessTests {
    private func assistant(_ id: String, tokens: Int) -> String {
        "{\"type\":\"assistant\",\"requestId\":\"\(id)\",\"message\":{\"usage\":{\"input_tokens\":\(tokens),\"output_tokens\":1}}}\n"
    }

    @Test func aTemporarySessionFileFailureDoesNotEraseTheLiveChart() async throws {
        let root = TestSandbox.tempDirectory("live-chart-transient-read")
        let home = root.appending(path: "claude")
        let session = home.appending(path: "sessions/live.json")
        let transcript = home.appending(path: "projects/\(ClaudeConfig.projectDirectoryName(for: root.path))/live.jsonl")
        for path in [session, transcript] { try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true) }
        let metadata = try JSONSerialization.data(withJSONObject: ["pid": 424242, "sessionId": "live", "cwd": root.path])
        try metadata.write(to: session)
        try Data(assistant("r1", tokens: 1000).utf8).write(to: transcript)
        let row = ProcessMonitor.PSRow(pid: 424242, ppid: 1, cpu: 0, rss: 1024, elapsed: 3600, args: "claude")
        let monitor = ProcessMonitor(rows: { _ in [row] }, claudeHome: home, codexHome: root.appending(path: "codex"))
        #expect(await monitor.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first?.contextSeries == [1000])
        func append(_ id: String, tokens: Int) throws {
            let handle = try FileHandle(forWritingTo: transcript)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(("{\"padding\":\"" + String(repeating: "x", count: 70_000) + "\"}\n" + assistant(id, tokens: tokens)).utf8))
        }
        try append("r2", tokens: 2000)
        #expect(await monitor.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first?.contextSeries == [1000, 2000])
        try Data("{".utf8).write(to: session)
        #expect(await monitor.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.isEmpty)
        try append("r3", tokens: 3000)
        try metadata.write(to: session)
        #expect(await monitor.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first?.contextSeries == [1000, 2000, 3000])
    }

    @Test func liveContextAcceptsJSONSpacingAndIgnoresNestedRecordTypes() throws {
        let file = TestSandbox.tempDirectory("live-context-json").appending(path: "session.jsonl")
        let content = """
        {"type": "assistant", "requestId": "r1", "message": {"usage": {"input_tokens": 42, "output_tokens": 1}}}
        {"type":"system","nested":{"type":"assistant"},"message":{"usage":{"input_tokens":999,"output_tokens":1}}}
        """
        try content.write(to: file, atomically: true, encoding: .utf8)
        #expect(ProcessMonitor.assistantSeries(in: file, bytes: 4096).series.map(\.tokens) == [42])
    }

    @Test func liveEndingUsesTheConversationRecordAndItsActualText() {
        let stopped = #"{"type": "user", "message": {"content": "[Request interrupted by user]"}}"#
        #expect(ProcessMonitor.endsInterrupted(Data(stopped.utf8)))
        let quoted = #"{"type":"user","message":{"content":"Why does it say [Request interrupted by user]?"}}"#
        #expect(!ProcessMonitor.endsInterrupted(Data(quoted.utf8)))
        let metadata = #"{"type":"progress","data":{"type":"user","text":"[Request interrupted by user]"}}"#
        #expect(!ProcessMonitor.endsInterrupted(Data(metadata.utf8)))
        let error = #"{"type": "assistant", "isApiErrorMessage": true, "error": "server_error", "message": {"content": "Internal server error"}}"#
        #expect(ProcessMonitor.conversationEnd(Data(error.utf8)).problem == "server_error")
    }
}

@Suite(.sandboxedWrites) struct UnplacedEditRobustnessTests {
    @Test(arguments: [false, true])
    func unresolvedAppliedEditsRemainVisibleAndCannotReadAsAllChecked(_ includeLocated: Bool) throws {
        let f = CursorEditFixture.self
        var bubbles = [f.bubble("relative", seconds: 5, tool: f.editV2("Sources/b.swift"))]
        if includeLocated { bubbles.append(f.bubble("absolute", seconds: 6, tool: f.editV2("/work/app/a.swift"))) }
        let home = try f.home("cursor-unplaced-visible", rows: f.rows("c1", bubbles: bubbles), project: nil)
        let record = try #require(CursorSessions.sessions(root: home, cutoff: .distantPast).records.first)
        #expect(record.filesChanged == 1)
        #expect(SessionChip.changedFiles.matches(record))
        let cell = HandoffCopy.filesCell(record, inTree: false)
        #expect(cell.text == "≥1")
        #expect(cell.help?.contains("working folder") == true)
        let restored = try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(record))
        #expect(HandoffCopy.filesCell(restored, inTree: false).text == "≥1")
        let now = f.at(120)
        var git = GitSnapshot()
        git.checkedAt = now
        git.locations["/work/app/a.swift"] = Located(location: .outsideCheckout, at: now)
        let facts = EditFacts.build([record], git: git, now: now)
        guard case .notChecked = facts.states[record.id] else {
            Issue.record("unlocated edits must prevent a complete git verdict"); return
        }
        #expect(!HandoffCopy.reportUncommitted(facts, now: now).contains("no session changed a file"))
    }

    @Test func anUnlocatedFailedEditDoesNotInventAChangedFile() throws {
        let f = CursorEditFixture.self
        let bubbles = [f.bubble("failed", seconds: 5, tool: f.editV2("Sources/b.swift", status: "error"))]
        let home = try f.home("cursor-unplaced-failed", rows: f.rows("c1", bubbles: bubbles), project: nil)
        let record = try #require(CursorSessions.sessions(root: home, cutoff: .distantPast).records.first)
        #expect(record.filesChanged == 0)
        #expect(!SessionChip.changedFiles.matches(record))
    }

    @Test(arguments: ["unread", "unplaced", "capped"])
    func partialChildRecordsKeepKnownChangesWithoutClaimingEverythingCommitted(_ missing: String) throws {
        let f = HandoffFixtures.self
        let path = f.project + "/a.swift"
        let root = f.session("root", files: [path: f.tally(edits: 1)])
        var child = f.session("child", files: missing == "unread" ? nil : [:])
        child.parentSessionId = root.sessionId
        if missing == "unplaced" { child.fileEditsUnplaced = 2 }
        if missing == "capped" { child.fileEditsBeyondCap = 3 }
        let records = SessionIndexer.rollUpChildren([root, child])
        let rolled = try #require(records.first { $0.id == root.id })
        #expect(HandoffCopy.filesCell(rolled, inTree: true).text == (missing == "capped" ? "≥3" : "≥1"))
        #expect(HandoffCopy.filesCell(rolled, inTree: false).text == "1")
        let committed = EditFacts.build(records, git: f.snapshot([path: .committed]), now: f.now)
        #expect(committed.states[root.id] == .notChecked(.incompleteRecords))
        #expect(committed.notCheckedSessions == 1)
        #expect(committed.reportIncompleteSessions == 1)
        let project = try #require(committed.projects[f.project])
        #expect(HandoffCopy.projectLine(project, now: f.now)?.contains("none uncommitted") == false)
        let modified = EditFacts.build(records, git: f.snapshot([path: .modified]), now: f.now)
        #expect(modified.states[root.id] == .someUncommitted(1))
        #expect(modified.notCheckedSessions == 1)
        #expect(modified.uncommitted.contains(root.id))
    }

    @Test func cappedCountsAcrossRunsCannotDoubleCountTheSameOmittedFiles() throws {
        let f = HandoffFixtures.self
        var root = f.session("root", files: [f.project + "/a.swift": f.tally(edits: 1)])
        root.fileEditsBeyondCap = 3
        var child = root
        child.sessionId = "child"; child.parentSessionId = "root"
        let rolled = try #require(SessionIndexer.rollUpChildren([root, child]).first { $0.id == root.id })
        // Both records can describe exactly the same four paths; seven is not a justified count.
        #expect(rolled.filesChangedInTree == 4)
        #expect(HandoffCopy.filesCell(rolled, inTree: true).text == "≥4")
        #expect(HandoffCopy.filesCell(rolled, inTree: false).text == "4")
    }

    @Test func cacheAuditsIgnoreDerivedCompletenessButCompareUnplacedEdits() {
        var source = HandoffFixtures.session()
        source.fileEditsUnplaced = 1
        var rolled = source
        rolled.fileEditsIncompleteInTree = true
        #expect(SessionAudit.differences(cached: rolled, fresh: source).isEmpty)
        rolled.fileEditsUnplaced = 2
        #expect(SessionAudit.differences(cached: rolled, fresh: source) == ["file changes"])
    }
}

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct PartialEditPresentationTests {
    @Test func anOrphanInspectorsFilesAgreeWithItsTableCount() throws {
        let f = HandoffFixtures.self
        var root = f.session("orphan", files: [:])
        root.parentSessionId = "outside-window"
        var child = f.session("child", files: [f.project + "/a.swift": f.tally(edits: 1)])
        child.parentSessionId = "orphan"
        let model = AppModel()
        model.sessions.sessions = SessionIndexer.rollUpChildren([root, child])
        model.rebuildCoverage()
        let rolled = try #require(model.sessions.sessions.first { $0.id == root.id })
        let changed = try #require(model.changedFiles(of: rolled))
        #expect(changed.files.count == 1)
        #expect(changed.files.count == rolled.filesChangedInTree)
    }

    @Test func unlocatedChangesStayVisibleAndReadableInBothAppearances() async throws {
        for located in [false, true] {
            for scheme in [ColorScheme.light, .dark] {
                let now = Date()
                var record = HandoffFixtures.session("unplaced", agent: .cursor, now: now,
                    files: located ? ["/code/atlas-web/Sources/Index.swift": HandoffFixtures.tally(edits: 1, added: 3, at: now)] : [:], ending: nil)
                record.fileEditsUnplaced = 2
                let model = AppModel(preferences: Preferences(defaults: InMemoryDefaults()))
                model.preferences.checkGitForEdits = false
                model.git = GitSnapshot(unavailable: .switchedOff)
                model.sessions.sessions = [record]
                model.rebuildCoverage()
                let root = Form { ChangedSection(session: record) { _ in } }.formStyle(.grouped)
                    .environmentObject(model).preferredColorScheme(scheme).background(HerdwayTheme.canvas)
                let size = NSSize(width: 420, height: 330)
                let (window, host) = RightClick.host(root, size: size)
                defer { window.close() }
                for _ in 0..<50 {
                    host.layoutSubtreeIfNeeded()
                    if AXTree.words(in: host).contains(where: { $0.contains("2 applied edits could not be located") }) { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let words = AXTree.words(in: host).joined(separator: " ")
                #expect(words.contains("2 applied edits could not be located"))
                #expect(words.contains(located ? "Changed at least 1 file" : "File changes recorded; their locations are unknown"))
                #expect(abs(host.frame.width - size.width) < 1)
                if let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
                    let folder = URL(fileURLWithPath: path)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try #require(Snapshotter.capture(window)).write(to: folder.appending(path: "audit-partial-edits-\(located ? "mixed" : "unlocated")-\(scheme).png"))
                }
            }
        }
    }
}
