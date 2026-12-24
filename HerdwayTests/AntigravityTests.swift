import Testing
import Foundation
@testable import Herdway

// Antigravity in place of Gemini CLI. Every fixture is built the way Antigravity 2.18.1 and `agy` 1.2.14 write their
// stores (`AntigravityFixtures.swift`; the evidence for each rule is beside it in `AntigravityStore.swift`), and
// every root points into the sandbox: nothing here reads this Mac's own `~/.gemini`.

// MARK: - The agent

@Suite struct AntigravityAgentTests {
    @Test func itIsNamedAndFoundWhereAntigravityKeepsItself() {
        let a = AgentKind.antigravity
        #expect(a.rawValue == "antigravity")
        #expect(a.displayName == "Antigravity" && a.shortName == "Antigravity" && a.compactLabel == "Ag")
        #expect(a.cliName == "agy")
        #expect(a.homeDirectory.path.hasSuffix("/.gemini/config"))
        #expect(a.dataDirectories.map(\.lastPathComponent) == ["antigravity", "antigravity-cli", "antigravity-ide"])
        #expect(a.sessionsReadable && !a.cachesQuotaLocally)
        #expect(a.instructionFileNames == ["GEMINI.md", "AGENTS.md"])
        #expect(a.projectSkillDirectories == [".agents/skills", ".agent/skills", "_agents/skills", "_agent/skills"])
        #expect(!AgentKind.allCases.map(\.rawValue).contains("gemini"), "Gemini CLI is no longer one of Herdway's agents")
    }

    /// `agy` (1.5.x) and the app (2.36.x) number their builds apart; each is judged against its own.
    @Test func eachProgramIsCheckedAgainstItsOwnVerifiedBuild() {
        #expect(VerifiedVersions.entry(for: .antigravity, cliPath: "/Users/ana/.local/bin/agy")?.version == "1.5.21")
        #expect(VerifiedVersions.entry(for: .antigravity, cliPath: "/Applications/Antigravity.app")?.version == "2.36.0")
        #expect(VerifiedVersions.entry(for: .antigravity)?.version == "1.5.21")
        func status(_ cli: String, _ version: String) -> AgentStatus {
            AgentStatus(kind: .antigravity, homeExists: true, cliPath: cli, version: version, homePath: "/x", dataSizeBytes: 0, lastActivity: nil)
        }
        #expect(VerifiedVersions.findings(agents: [status("/Applications/Antigravity.app", "2.36.0")], sessions: []).isEmpty,
                "the verified app build raises no finding")
        #expect(VerifiedVersions.findings(agents: [status("/Users/ana/.local/bin/agy", "1.6.0")], sessions: []).count == 1)
    }
}

// MARK: - Conversations

@Suite struct AntigravityVarintTests {
    @Test func overflowingScalarsAndLengthsAreNotReadableMessages() {
        let overflow = [UInt8](repeating: 0x80, count: 9) + [0x02]
        #expect(ProtoMessage(Data([0x08] + overflow)) == nil)
        #expect(ProtoMessage(Data([0x0a] + overflow)) == nil)
        let maximum = [UInt8](repeating: 0xff, count: 9) + [0x01]
        #expect(ProtoMessage(Data([0x08] + maximum))?.varint(1) == UInt64.max)
    }

    @Test func malformedPackedStepsNeverReturnPartialOrWrappedReferences() throws {
        let overflow = [UInt8](repeating: 0x80, count: 9) + [0x02]
        let payloads: [[UInt8]] = [[1, 0x80], [1] + overflow,
                                  [UInt8](repeating: 0x80, count: 10) + [0]]
        for payload in payloads {
            let message = try #require(ProtoMessage(Data([0x0a, UInt8(payload.count)] + payload)))
            #expect(message.varints(1) == nil)
        }
        let maximum = [UInt8](repeating: 0xff, count: 9) + [0x01]
        // Include a non-zero slice offset and both packed and unpacked representations.
        let bytes: [UInt8] = [0xff, 0x08, 7, 0x0a, 11, 1] + maximum
        let message = try #require(ProtoMessage(bytes.dropFirst()))
        #expect(message.varints(1) == [7, 1, UInt64.max])
    }

    @Test func aRequestWithMalformedStepReferencesIsNotCountedAsACompleteGeneration() {
        var generation = ProtoWriter()
        generation.message(AntigravityProto.chatModel) { chat in
            chat.message(AntigravityProto.usage) { usage in
                usage.int(AntigravityProto.inputTokens, 100)
            }
        }
        #expect(AntigravityRequest(Data(generation.bytes))?.usage?.input == 100)
        generation.data(AntigravityProto.stepIndices, [1, 0x80])
        #expect(AntigravityRequest(Data(generation.bytes)) == nil)
    }
}

@Suite(.sandboxedWrites)
struct AntigravityConversationTests {
    private func source(_ file: URL, product: String = "antigravity-cli", summary: AntigravitySummary? = nil) -> AntigravityConversations.Source {
        AntigravityConversations.Source(file: file, product: product, summary: summary)
    }

    /// Every request's own `usage`: input without its cached part, cache reads, output with thinking in it.
    @Test func tokensAreEachRequestsOwnCounters() throws {
        let data = TestSandbox.tempDirectory("ag-usage")
        let created = Date(timeIntervalSince1970: 1_790_000_000)
        let file = try AntigravityFixture.conversation("c1", in: data, requests: [
            .init(input: 16_480, output: 986, cacheRead: 0, thinking: 900),
            .init(input: 5_354, output: 101, cacheRead: 12_208, thinking: 40),
            .init(input: 3_978, output: 122, cacheRead: 28_554, thinking: 0, model: "Gemini 3.6 Flash (High)", window: 128_000),
        ], prompt: "Fix the flaky test", tools: [nil, "run_command", "view_file"], workspace: "/work/app", created: created, branch: "main")
        let r = try #require(AntigravityConversations.parse(source(file), projects: [:]).record)
        #expect(r.agent == .antigravity && r.sessionId == "c1")
        #expect(r.usage.input == 16_480 + 5_354 + 3_978)
        #expect(r.usage.cacheRead == 12_208 + 28_554)
        #expect(r.usage.output == 986 + 101 + 122)
        #expect(r.usage.reasoning == 940)
        #expect(r.turns == 3 && r.userMessages == 1)
        #expect(r.firstTurnContextTokens == 16_480)
        #expect(r.lastContextTokens == 3_978 + 28_554)
        #expect(r.contextWindow == 128_000, "the window the last request ran against")
        #expect(r.models == ["Gemini 3.5 Flash (High)", "Gemini 3.6 Flash (High)"])
        #expect(r.toolCalls == ["run_command": 1, "view_file": 1])
        #expect(r.projectPath == "/work/app" && r.gitBranch == "main")
        #expect(r.firstPrompt == "Fix the flaky test" && r.title == "Fix the flaky test")
        #expect(abs((r.startedAt ?? .distantPast).timeIntervalSince(created)) < 0.001)
        #expect(r.costEstimate == nil, "Antigravity bills by plan; its model labels have no per-token price")
        #expect(r.usageAvailability?.isComplete == true && r.usageAvailability?.has(.reasoning) == true)
        #expect(r.source == "agy")
        #expect(r.resumeCommand == "agy --conversation=c1")
        #expect(r.transcriptPath == file.path && r.transcriptBytes > 0)
    }

    /// A request retried after a malformed answer carries every attempt in `usage`, which is what was spent; the prompt
    /// it was sent is its last attempt's.
    @Test func aRetriedRequestCountsEveryAttemptAndMeasuresTheLast() throws {
        let data = TestSandbox.tempDirectory("ag-retry")
        var retried = AntigravityFixture.Request(input: 458 + 13_150, output: 348 + 221, cacheRead: 162_435 + 150_248)
        retried.attempts = [(458, 162_435, 348), (13_150, 150_248, 221)]
        let file = try AntigravityFixture.conversation("c2", in: data, requests: [retried])
        let r = try #require(AntigravityConversations.parse(source(file), projects: [:]).record)
        #expect(r.usage.input == 13_608 && r.usage.cacheRead == 312_683 && r.usage.output == 569)
        #expect(r.lastContextTokens == 13_150 + 150_248)
    }

    /// A request that never reached a model is a request, and spent nothing.
    @Test func aRequestWithNoUsageAddsNothing() throws {
        let data = TestSandbox.tempDirectory("ag-unrecorded")
        let file = try AntigravityFixture.conversation("c3", in: data, requests: [.init(recorded: false)])
        let r = try #require(AntigravityConversations.parse(source(file), projects: [:]).record)
        #expect(r.turns == 1 && r.usage.total == 0)
        #expect(r.usageAvailability == .absent)
        #expect(r.firstTurnContextTokens == nil)
    }

    /// Counters are held to `TokenUsage.readableCountLimit` as they are read: two near `UInt64.max` used to trap.
    @Test func absurdCountersAreReadNotFatal() throws {
        let data = TestSandbox.tempDirectory("ag-absurd")
        let huge = Int.max
        let file = try AntigravityFixture.conversation("c4", in: data, requests: [.init(input: huge, output: huge, cacheRead: huge, thinking: huge),
                                                                                  .init(input: huge, output: -1, cacheRead: huge)])
        let r = try #require(AntigravityConversations.parse(source(file), projects: [:]).record)
        let limit = TokenUsage.readableCountLimit
        #expect(r.usage.input == 2 * limit && r.usage.cacheRead == 2 * limit)
        #expect(r.lastContextTokens == 2 * limit)
    }

    /// Nothing asked and nothing done is not a session; a file that is no database is not a conversation, and neither
    /// is a read that failed.
    @Test func anEmptyConversationAndAMalformedFileAreNotSessions() throws {
        let data = TestSandbox.tempDirectory("ag-empty")
        let empty = data.appending(path: "conversations/empty.db")
        try AntigravityFixture.exec(empty, "CREATE TABLE steps (idx integer, step_type integer, metadata blob); CREATE TABLE gen_metadata (idx integer, data blob);")
        let parsed = AntigravityConversations.parse(source(empty), projects: [:])
        #expect(parsed.record == nil && !parsed.readFailed)
        let bare = data.appending(path: "conversations/bare.db")
        try AntigravityFixture.exec(bare, "CREATE TABLE unrelated (x integer);")
        #expect(AntigravityConversations.parse(source(bare), projects: [:]).record == nil)
        let garbage = data.appending(path: "conversations/garbage.db")
        try Data("not a database at all".utf8).write(to: garbage)
        let read = AntigravityConversations.parse(source(garbage), projects: [:])
        #expect(read.record == nil && !read.readFailed)
    }

    /// The folder: the trajectory's own workspace, then the index's, then the registered project's.
    @Test func theProjectComesFromTheConversationThenTheIndexThenTheRegistry() throws {
        let data = TestSandbox.tempDirectory("ag-project")
        let none = try AntigravityFixture.conversation("p1", in: data, requests: [.init(input: 10)], workspace: nil, project: "proj-1")
        #expect(AntigravityConversations.parse(source(none), projects: ["proj-1": "/work/registered"]).record?.projectPath == "/work/registered")
        var summary = AntigravitySummary(id: "p1")
        summary.workspaces = ["/work/indexed"]
        #expect(AntigravityConversations.parse(source(none, summary: summary), projects: ["proj-1": "/work/registered"]).record?.projectPath == "/work/indexed")
        #expect(AntigravityConversations.parse(source(none), projects: [:]).record?.projectPath == "", "no folder at all")
        let own = try AntigravityFixture.conversation("p2", in: data, requests: [.init(input: 10)], workspace: "/work/own")
        #expect(AntigravityConversations.parse(source(own, summary: summary), projects: [:]).record?.projectPath == "/work/own")
    }

    /// A sub-agent's conversation names its parent and rolls up onto it; it has no Resume of its own, and nor does an
    /// app conversation.
    @Test func aSubAgentIsAChildOfItsConversation() throws {
        let data = TestSandbox.tempDirectory("ag-child")
        let parent = try AntigravityFixture.conversation("parent", in: data, requests: [.init(input: 100, output: 10)])
        let child = try AntigravityFixture.conversation("child", in: data, requests: [.init(input: 40, output: 4)], parent: "parent")
        let p = try #require(AntigravityConversations.parse(source(parent, product: "antigravity"), projects: [:]).record)
        let c = try #require(AntigravityConversations.parse(source(child), projects: [:]).record)
        #expect(c.isSubagent && c.parentSessionId == "parent" && c.resumeCommand == nil)
        #expect(p.resumeCommand == nil && p.source == "app")
        let rolled = SessionIndexer.rollUpChildren([p, c])
        #expect(rolled.first { $0.sessionId == "parent" }?.childUsage.input == 40)
    }

    /// A model call Antigravity makes for itself — a title, a compaction — is a checkpoint step with usage of its own and
    /// no request row; it is counted. A step whose request row lists it carries a copy, which is not.
    @Test func aCheckpointsOwnModelCallIsCountedOnce() throws {
        let data = TestSandbox.tempDirectory("ag-checkpoint")
        let file = try AntigravityFixture.conversation("k1", in: data, requests: [.init(input: 1_000, output: 100, cacheRead: 5_000)], tools: ["view_file"])
        var copy = AntigravityFixture.stepMetadata(created: Date(), tool: nil)
        copy.message(9) { AntigravityFixture.usage(&$0, input: 1_000, output: 100, cacheRead: 5_000, thinking: 0) }
        var own = AntigravityFixture.stepMetadata(created: Date(), tool: nil)
        own.message(9) { AntigravityFixture.usage(&$0, input: 300, output: 40, cacheRead: 9_000, thinking: 0) }
        try AntigravityFixture.exec(file, "UPDATE steps SET metadata = X'\(copy.hex)' WHERE idx = 1; INSERT INTO steps (idx, step_type, status, metadata) VALUES (9, 23, 3, X'\(own.hex)');")
        let r = try #require(AntigravityConversations.parse(source(file), projects: [:]).record)
        #expect(r.usage.input == 1_300 && r.usage.cacheRead == 14_000 && r.usage.output == 140)
        #expect(r.turns == 1, "a checkpoint is not a request of the conversation's")
        #expect(r.lastContextTokens == 6_000, "nor its prompt the conversation's context")
    }

    /// A cache write is part of the prompt, as Claude Code's is: the first request to a Claude model writes most of it.
    @Test func cacheWritesArePartOfThePromptSize() throws {
        let data = TestSandbox.tempDirectory("ag-cache-write")
        let file = try AntigravityFixture.conversation("w1", in: data, requests: [.init(input: 500, output: 80, cacheWrite: 15_000),
                                                                                  .init(input: 300, output: 60, cacheRead: 15_000)])
        let r = try #require(AntigravityConversations.parse(source(file), projects: [:]).record)
        #expect(r.usage.cacheWrite5m == 15_000)
        #expect(r.firstTurnContextTokens == 15_500 && r.lastContextTokens == 15_300)
    }

    /// An older conversation is encrypted: it is listed from its index row, with no token count claimed.
    @Test func anEncryptedConversationIsListedWithoutTokens() throws {
        let data = TestSandbox.tempDirectory("ag-encrypted")
        let file = try AntigravityFixture.encrypted("old", in: data)
        var s = AntigravitySummary(id: "old")
        s.title = "Fixing Home Page Flicker"; s.stepCount = 95; s.workspaces = ["/work/site"]
        s.lastModified = Date(timeIntervalSince1970: 1_774_000_000)
        let r = try #require(AntigravityConversations.parse(source(file, product: "antigravity", summary: s), projects: [:]).record)
        #expect(r.title == "Fixing Home Page Flicker" && r.projectPath == "/work/site")
        #expect(r.usage.total == 0 && r.usageAvailability == .absent && r.turns == 0)
        #expect(r.endedAt == s.lastModified && r.startedAt == nil)
        #expect(AntigravityConversations.parse(source(file), projects: [:]).record == nil, "with no index row there is nothing to say")
    }

    /// An encrypted `agy` conversation often has a transcript beside it: its start, prompt, counts and tools come from
    /// there, and still no tokens.
    @Test func anEncryptedConversationIsFilledFromItsTranscript() throws {
        let data = TestSandbox.tempDirectory("ag-encrypted-log")
        let file = try AntigravityFixture.encrypted("e1", in: data)
        var s = AntigravitySummary(id: "e1")
        s.preview = "Optimizing the landing page"; s.stepCount = 4; s.lastModified = AntigravitySummaries.date("2026-05-22 02:15:34+00:00")
        let withoutLog = AntigravityConversations.fingerprint(source(file, summary: s))
        try AntigravityFixture.transcript("e1", in: data, lines: [
            ["step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE", "created_at": "2026-05-22T02:00:00Z",
             "content": "<USER_REQUEST>\nPolish the landing page\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\ntime\n</ADDITIONAL_METADATA>"],
            ["step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-05-22T02:00:05Z",
             "content": "Looking.", "tool_calls": [
                ["name": "view_file", "args": ["AbsolutePath": "/w/index.html"]],
                ["name": "call_mcp_tool", "args": ["ServerName": "memopier", "ToolName": "pickup"]]]],
            ["step_index": 2, "source": "MODEL", "type": "VIEW_FILE", "status": "DONE", "created_at": "2026-05-22T02:00:06Z", "content": "<html>"],
            ["step_index": 3, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-05-22T02:15:34Z", "content": "Done."],
        ])
        let r = try #require(AntigravityConversations.parse(source(file, summary: s), projects: [:]).record)
        #expect(r.title == "Optimizing the landing page" && r.firstPrompt == "Polish the landing page")
        #expect(r.startedAt == ClaudeTranscripts.date("2026-05-22T02:00:00Z") && r.endedAt == ClaudeTranscripts.date("2026-05-22T02:15:34Z"))
        #expect(r.userMessages == 1 && r.turns == 2 && r.toolCalls == ["view_file": 1, "mcp__memopier__pickup": 1])
        #expect(r.usage.total == 0 && r.usageAvailability == .absent)
        #expect(AntigravityConversations.fingerprint(source(file, summary: s)) != withoutLog, "the transcript is part of what the record was built from")
        let logOnly = try #require(AntigravityConversations.parse(source(file), projects: [:]).record)
        #expect(logOnly.title == "Polish the landing page")
        #expect(logOnly.userMessages == 1 && logOnly.turns == 2)
        #expect(logOnly.startedAt == r.startedAt && logOnly.endedAt == r.endedAt)
        #expect(logOnly.projectAssociation?.location == .unknown && logOnly.usageAvailability == .absent)
        #expect(logOnly.resumeCommand == nil && logOnly.resumeDirectorySource == nil)
    }

    /// The same conversation in two folders is one: a readable `.db` over an encrypted copy, the newer of two alike, and
    /// the index row written last.
    @Test func theListingKeepsOneFilePerConversation() throws {
        let gemini = TestSandbox.tempDirectory("ag-listing")
        let app = gemini.appending(path: "antigravity"), cli = gemini.appending(path: "antigravity-cli"), ide = gemini.appending(path: "antigravity-ide")
        try AntigravityFixture.encrypted("shared", in: ide)
        try AntigravityFixture.conversation("shared", in: app, requests: [.init(input: 10)])
        try AntigravityFixture.encrypted("twice", in: app)
        let newer = try AntigravityFixture.encrypted("twice", in: ide)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: app.appending(path: "conversations/twice.pb").path)
        try AntigravityFixture.conversation("aged", in: cli, requests: [.init(input: 10)])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)], ofItemAtPath: cli.appending(path: "conversations/aged.db").path)
        try AntigravityFixture.summaries(in: app, [.init(id: "shared", title: "Stale title", modified: Date().addingTimeInterval(-7_200))])
        try AntigravityFixture.summaries(in: cli, [.init(id: "shared", title: "Current title", modified: Date().addingTimeInterval(-60)),
                                                   .init(id: "aged", title: "Old", modified: Date().addingTimeInterval(-40 * 86_400))])

        let listing = AntigravityConversations.listing(cutoff: Date().addingTimeInterval(-7 * 86_400), roots: [app, cli, ide])
        let byId = Dictionary(uniqueKeysWithValues: listing.sources.map { ($0.id, $0) })
        #expect(Set(byId.keys) == ["shared", "twice"])
        #expect(byId["shared"]?.file.pathExtension == "db" && byId["shared"]?.product == "antigravity")
        #expect(byId["shared"]?.summary?.title == "Current title")
        #expect(byId["twice"]?.file.resolvingSymlinksInPath().path == newer.resolvingSymlinksInPath().path)
        #expect(listing.depth.outsideWindow == 1)
        #expect(listing.unreadableIndexes.isEmpty)
    }

    /// A summary that changes — Antigravity names a conversation after it starts — re-reads it, as a file change does.
    @Test func theFingerprintFollowsTheIndexRowToo() throws {
        let data = TestSandbox.tempDirectory("ag-fingerprint")
        let file = try AntigravityFixture.conversation("f1", in: data, requests: [.init(input: 10)])
        var s = AntigravitySummary(id: "f1")
        let before = AntigravityConversations.fingerprint(source(file, summary: s))
        s.title = "Named later"
        #expect(AntigravityConversations.fingerprint(source(file, summary: s)) != before)
        #expect(AntigravityConversations.fingerprint(source(file, summary: s)) == AntigravityConversations.fingerprint(source(file, summary: s)))
    }

    @Test func theIndexDatetimeIsReadInEveryShapeGoWritesIt() {
        let d = AntigravitySummaries.date("2026-09-30 23:42:10.003091+00:00")
        #expect(d.map { abs($0.timeIntervalSince1970 - 1_790_811_730.003091) < 0.000_01 } == true)
        #expect(AntigravitySummaries.date("2026-05-22 02:15:34.24863+00:00") != nil, "a fraction of five digits")
        #expect(AntigravitySummaries.date("2026-05-22 04:15:34+02:00")?.timeIntervalSince1970 == AntigravitySummaries.date("2026-05-22 02:15:34+00:00")?.timeIntervalSince1970)
        #expect(AntigravitySummaries.date("0001-01-01 00:00:00+00:00") == nil, "the zero time of a conversation that never ran")
        #expect(AntigravitySummaries.date("yesterday") == nil)
        #expect(AntigravitySummaries.workspaceList(#"["file:///Users/ana/app","https://x"]"#) == ["/Users/ana/app"])
        #expect(AntigravitySummaries.workspaceList("").isEmpty)
    }

    /// The whole pass: records, the encrypted note, a second launch from the cache, and the audit's re-read agreeing.
    @Test func theIndexerReadsAntigravityAndRestoresItByFingerprint() async throws {
        let home = TestSandbox.tempDirectory("ag-index")
        let app = home.appending(path: "gemini/antigravity")
        try AntigravityFixture.conversation("live", in: app, requests: [.init(input: 1_000, output: 50, cacheRead: 200)])
        try AntigravityFixture.encrypted("old", in: app)
        try AntigravityFixture.summaries(in: app, [.init(id: "old", title: "Earlier work", steps: 12), .init(id: "live", title: "Current work")])
        try AntigravityFixture.exec(app.appending(path: "conversations/empty.db"), "CREATE TABLE steps (idx integer, step_type integer, metadata blob, step_payload blob); CREATE TABLE gen_metadata (idx integer, data blob);")
        try Data("not a database".utf8).write(to: app.appending(path: "conversations/garbage.db"))
        let cache = home.appending(path: "cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let first = await TestSandbox.sessionIndexer(cacheDirectory: cache, claudeProjectsRoot: home.appending(path: "none/projects"), codexHome: home.appending(path: "none/codex"),
                                         antigravityRoots: [app], openCodeDatabase: home.appending(path: "none/oc.db"), copilotDatabase: home.appending(path: "none/cp.db"),
                                         cursorUserDirectory: home.appending(path: "none-cursor"))
            .pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        let records = first.index.sessions.filter { $0.agent == .antigravity }
        #expect(Set(records.map(\.title)) == ["Current work", "Earlier work"])
        let cov = try #require(first.index.coverage[.antigravity])
        #expect(cov.filesSeen == 4, "\(cov.filesSeen)")
        #expect(cov.filesSkipped == 1 && cov.errors == 1, "skipped \(cov.filesSkipped), errors \(cov.errors)")
        #expect(cov.note?.contains("1 Antigravity conversation file is not a database and was skipped.") == true)
        #expect(cov.note?.contains("1 conversation from before Antigravity's SQLite records is stored encrypted") == true)
        let second = await TestSandbox.sessionIndexer(cacheDirectory: cache, claudeProjectsRoot: home.appending(path: "none/projects"), codexHome: home.appending(path: "none/codex"),
                                          antigravityRoots: [app], openCodeDatabase: home.appending(path: "none/oc.db"), copilotDatabase: home.appending(path: "none/cp.db"),
                                          cursorUserDirectory: home.appending(path: "none-cursor"),
                                          audit: SessionAudit.Policy(maxRecords: 100, maxBytes: 1 << 40, suspectMismatches: 3))
            .pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        #expect(second.reused == 2 && second.reindexed == 0)
        #expect(second.index.coverage[.antigravity]?.audit?.repaired ?? 0 == 0)
        #expect(second.auditedPaths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
                == [app.appending(path: "conversations/live.db").resolvingSymlinksInPath().path], "only the readable conversation has anything to re-read")
    }
}

// MARK: - What Antigravity loads

@Suite(.sandboxedWrites)
struct AntigravityInventoryTests {
    private let scanner = InventoryScanner()

    /// "Only `always_on` rules are loaded unconditionally"; the template's default trigger is `always_on`.
    @Test func aWorkspaceRuleLoadsAsItsTriggerSays() {
        #expect(InstructionScanner.antigravityPolicy(trigger: nil, globs: nil) == .always)
        #expect(InstructionScanner.antigravityPolicy(trigger: "always_on", globs: nil) == .always)
        #expect(InstructionScanner.antigravityPolicy(trigger: "model_decision", globs: nil) == .agentDecides)
        #expect(InstructionScanner.antigravityPolicy(trigger: "glob", globs: ["src/**/*.ts, test/*.ts"]) == .pathScoped(["src/**/*.ts", "test/*.ts"]))
        #expect(InstructionScanner.antigravityPolicy(trigger: "glob", globs: []) == .onDemand)
        #expect(InstructionScanner.antigravityPolicy(trigger: "manual", globs: nil) == .onDemand)
    }

    /// A project's `.agents/` root: rules with their triggers, workflows as commands, named hooks, plugins and skills —
    /// and GEMINI.md and AGENTS.md beside it, both read, with Antigravity's 24,000-byte cap said.
    @Test func aProjectsCustomizationRootIsRead() throws {
        let project = TestSandbox.tempDirectory("ag-project-root")
        let p = project.path
        func put(_ rel: String, _ text: String) throws {
            let u = project.appending(path: rel)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: u, atomically: true, encoding: .utf8)
        }
        try put("GEMINI.md", String(repeating: "Use tabs.\n", count: 2_500))
        try put("AGENTS.md", "Run the tests.\n")
        try put(".agents/rules/style.md", "---\ntrigger: always_on\n---\nPrefer small functions.\n")
        try put(".agents/rules/api.md", "---\ntrigger: glob\nglob: src/api/**\ndescription: API rules\n---\nValidate input.\n")
        try put(".agents/rules/docs.md", "---\ntrigger: model_decision\ndescription: When writing docs\n---\nWrite plainly.\n")
        try put(".agents/workflows/release.md", "---\ndescription: Cut a release\n---\nTag and push.\n")
        try put(".agents/workflows/old.md.bak", "archived by migrate-workflows")
        try put(".agents/skills/lint/SKILL.md", "---\nname: lint\ndescription: Lint the code\n---\nRun the linter.\n")
        try put(".agent/skills/legacy/SKILL.md", "---\nname: legacy\ndescription: An older root\n---\nStill read.\n")
        try put(".agents/hooks.json", #"{"lint":{"PostToolUse":[{"matcher":"run_command","hooks":[{"command":"./scripts/lint.sh","timeout":10}]}]},"off":{"enabled":false,"Stop":[{"command":"echo done"}]}}"#)
        try put(".agents/scripts/lint.sh", "#!/bin/sh\n")
        try put(".agents/plugins/kit/plugin.json", #"{"name":"Team Kit"}"#)
        try put(".agents/plugins/kit/mcp_config.json", #"{"mcpServers":{"db":{"command":"/bin/echo","args":["${PLUGIN_ROOT}/db"]}}}"#)
        try put(".agents/plugins/kit/rules/AGENTS.md", "Plugin rule.\n")

        var inv = Inventory()
        var locations: [String] = []
        let config = AntigravityConfig(home: TestSandbox.tempDirectory("ag-empty-config"))
        scanner.scanProject(p, inv: &inv, installed: [.antigravity], claude: ClaudeConfig(), codex: CodexConfig(), antigravity: config,
                            addLocation: { url, _, owner, visible, _ in if visible.contains(.antigravity) { locations.append(url.lastPathComponent + "@" + (owner?.rawValue ?? "shared")) } },
                            home: TestSandbox.tempDirectory("ag-home"))

        let gemini = try #require(inv.instructionFiles.first { $0.kind == .geminiMd })
        #expect(gemini.loadedBy == [.antigravity])
        #expect(gemini.warnings.contains { $0.contains("24,000-byte") })
        #expect(inv.instructionFiles.first { $0.kind == .agentsMd }?.loadedBy.contains(.antigravity) == true)
        let rules = Dictionary(uniqueKeysWithValues: inv.instructionFiles.filter { $0.kind == .antigravityRule }.map { (URL(fileURLWithPath: $0.path).lastPathComponent, $0) })
        #expect(rules["style.md"]?.loadPolicy == .always)
        #expect(rules["api.md"]?.loadPolicy == .pathScoped(["src/api/**"]) && rules["api.md"]?.description == "API rules")
        #expect(rules["docs.md"]?.loadPolicy == .agentDecides)
        #expect(rules["AGENTS.md"]?.loadPolicy == .always, "a plugin's rules/AGENTS.md")
        #expect(inv.commands.filter { $0.agent == .antigravity }.map(\.name) == ["release"])
        #expect(inv.commands.first?.kind == .antigravityWorkflow && inv.commands.first?.description == "Cut a release")
        let hooks = inv.hooks.filter { $0.agent == .antigravity }
        #expect(hooks.count == 2)
        let lint = try #require(hooks.first { $0.event == "PostToolUse" })
        #expect(lint.matcher == "run_command" && lint.timeoutSeconds == 10 && lint.enabled)
        #expect(lint.scriptPath == project.appending(path: ".agents/scripts/lint.sh").standardizedFileURL.path, "relative to the folder hooks.json is in")
        #expect(lint.scriptExists == true)
        #expect(hooks.first { $0.event == "Stop" }?.enabled == false)
        let plugin = try #require(inv.plugins.first { $0.agent == .antigravity })
        #expect(plugin.name == "Team Kit" && plugin.enabled && plugin.mcpServerCount == 1 && plugin.scope == .project)
        let server = try #require(inv.mcpServers.first { $0.agent == .antigravity })
        #expect(server.pluginId == plugin.identifier && server.enabled)
        #expect(locations.contains("skills@shared"), ".agents/skills is listed once, for every agent that reads it")
        #expect(locations.contains("skills@antigravity"), "an .agent/ root's skills")
    }

    /// The global root: `~/.gemini/GEMINI.md` beside it, rules in its `rules/`, workflows, named hooks and MCP servers.
    @Test func theGlobalRootIsRead() throws {
        let gemini = TestSandbox.tempDirectory("ag-global")
        let home = gemini.appending(path: "config")
        func put(_ rel: String, _ text: String) throws {
            let u = gemini.appending(path: rel)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: u, atomically: true, encoding: .utf8)
        }
        try put("GEMINI.md", "## Gemini Added Memories\n- Prefer Noto fonts.\n")
        try put("config/rules/tone.md", "---\ntrigger: always_on\n---\nBe brief.\n")
        try put("config/global_workflows/ship.md", "Ship it.\n")
        try put("config/hooks.json", #"{"g":{"Stop":[{"command":"echo bye"}]}}"#)
        try put("config/mcp_config.json", #"{"mcpServers":{"db":{"command":"/bin/echo"}}}"#)
        var inv = Inventory()
        InventoryScanner().scanAntigravityUser(&inv, antigravity: AntigravityConfig(home: home), addLocation: { _, _, _, _, _ in })
        #expect(inv.instructionFiles.map { "\($0.kind.rawValue) \(URL(fileURLWithPath: $0.path).lastPathComponent)" }.sorted()
                == ["antigravityRule tone.md", "userGeminiMd GEMINI.md"])
        #expect(inv.instructionFiles.allSatisfy { $0.projectPath == nil && $0.loadedBy == [.antigravity] })
        #expect(inv.commands.map(\.name) == ["ship"])
        #expect(inv.hooks.map(\.event) == ["Stop"])
        #expect(inv.mcpServers.map(\.name) == ["db"])
    }

    /// `config.json` wins wherever it has an entry; with none, the plugin's own `"disabled": true` keeps it off.
    @Test func aPluginsSwitchIsTheUsersThenItsOwn() throws {
        let home = TestSandbox.tempDirectory("ag-config")
        try #"{"plugins":{"on-by-user":{"enabled":true},"off-by-user":{"enabled":false}}}"#.write(to: home.appending(path: "config.json"), atomically: true, encoding: .utf8)
        let config = AntigravityConfig(home: home)
        #expect(config.pluginEnabled(directory: URL(fileURLWithPath: "/p/on-by-user"), manifest: ["disabled": true]).enabled)
        let off = config.pluginEnabled(directory: URL(fileURLWithPath: "/p/off-by-user"), manifest: nil)
        #expect(!off.enabled && off.reason?.contains("config.json") == true)
        #expect(!config.pluginEnabled(directory: URL(fileURLWithPath: "/p/ships-off"), manifest: ["disabled": true]).enabled)
        #expect(config.pluginEnabled(directory: URL(fileURLWithPath: "/p/plain"), manifest: [:]).enabled)
    }

    /// `mcp_config.json`: `command` servers are stdio, `serverUrl` streamable HTTP, `disabled` is off, and the tool lists
    /// are camel case. The file 2.0 left behind in `~/.gemini/antigravity` is read only when the new one is not there.
    @Test func mcpConfigIsReadInAntigravitysOwnKeys() throws {
        let gemini = TestSandbox.tempDirectory("ag-mcp")
        let home = gemini.appending(path: "config")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gemini.appending(path: "antigravity"), withIntermediateDirectories: true)
        try #"{"mcpServers":{"legacy":{"command":"/bin/echo"}}}"#.write(to: gemini.appending(path: "antigravity/mcp_config.json"), atomically: true, encoding: .utf8)
        #expect(AntigravityConfig(home: home).mcpServers.keys.sorted() == ["legacy"])
        try #"{"mcpServers":{"local":{"command":"/bin/echo","disabledTools":["drop"]},"remote":{"serverUrl":"https://mcp.example.com/mcp"},"off":{"command":"/bin/echo","disabled":true}}}"#
            .write(to: home.appending(path: "mcp_config.json"), atomically: true, encoding: .utf8)
        let config = AntigravityConfig(home: home)
        let servers = MCPScanner.fromJSONMap(config.mcpServers, agent: .antigravity, scope: .user, projectPath: nil, pluginId: nil, sourceFile: config.mcpConfigFile.path)
        let byName = Dictionary(uniqueKeysWithValues: servers.map { ($0.name, $0) })
        #expect(byName["local"]?.transport == .stdio && byName["local"]?.toolDenyList == ["drop"])
        #expect(byName["remote"]?.transport == .http && byName["remote"]?.url == "https://mcp.example.com/mcp")
        #expect(byName["off"]?.enabled == false)
        #expect(byName["legacy"] == nil)
    }

    /// The projects Antigravity registered, in either resource shape, and the folders `agy` trusts.
    @Test func registeredProjectsAndTrustedWorkspacesAreKnownProjects() throws {
        let gemini = TestSandbox.tempDirectory("ag-projects")
        let projects = gemini.appending(path: "config/projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try #"{"id":"a","name":"app","projectResources":{"resources":[{"gitFolder":{"folderUri":"file:///work/app","defaultBranch":"main"}}]}}"#
            .write(to: projects.appending(path: "a.json"), atomically: true, encoding: .utf8)
        try #"{"id":"b","name":"tk","projectResources":{"resources":[{"folderUri":"file:///work/tk"}]}}"#
            .write(to: projects.appending(path: "b.json"), atomically: true, encoding: .utf8)
        try #"{"id":"default-cli-project","name":"CLI Project","projectResources":{}}"#.write(to: projects.appending(path: "default-cli-project.json"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: gemini.appending(path: "antigravity-cli"), withIntermediateDirectories: true)
        try #"{"model":"Gemini 3.1 Pro (High)","trustedWorkspaces":["/work/trusted"]}"#.write(to: gemini.appending(path: "antigravity-cli/settings.json"), atomically: true, encoding: .utf8)
        let config = AntigravityConfig(home: gemini.appending(path: "config"))
        #expect(config.projects == ["a": "/work/app", "b": "/work/tk"])
        #expect(config.cliTrustedWorkspaces == ["/work/trusted"])
        #expect(AntigravityConfig.path(fromFileURI: "file:///Users/ana/My%20App") == "/Users/ana/My App")
        #expect(AntigravityConfig.path(fromFileURI: "https://example.com/x") == nil)
    }

    /// Named hooks, numbered per event across names, so two with the same event and matcher stay two rows.
    @Test func namedHooksDoNotFoldIntoOneRow() {
        let doc: [String: Any] = [
            "a": ["PreToolUse": [["matcher": "*", "hooks": [["command": "echo a"]]]]],
            "b": ["PreToolUse": [["matcher": "*", "hooks": [["command": "echo b"]]]], "PreInvocation": [["command": "echo c"]]],
        ]
        let hooks = HookScanner.parseAntigravity(doc, source: .init(file: "/x/hooks.json", agent: .antigravity, scope: .user, projectPath: nil, pluginId: nil))
        #expect(hooks.count == 3 && Set(hooks.map(\.id)).count == 3)
        #expect(hooks.filter { $0.event == "PreToolUse" }.allSatisfy { $0.firesOnEveryTool })
        #expect(hooks.first { $0.event == "PreInvocation" }?.command == "echo c")
    }
}

// MARK: - What Antigravity costs at startup

@Suite(.sandboxedWrites)
struct AntigravityForecastTests {
    /// `~/.gemini/GEMINI.md`, the project's GEMINI.md and AGENTS.md, and its always-on rules are charged; a rule offered
    /// by description is listed as deferred.
    @Test func theForecastChargesWhatAntigravityLoads() {
        func record(_ kind: InstructionKind, _ path: String, project: String?, tokens: Int, policy: LoadPolicy = .always) -> InstructionFileRecord {
            InstructionFileRecord(kind: kind, path: path, projectPath: project, loadedBy: [.antigravity], loadPolicy: policy, lines: 10, bytes: tokens * 4,
                                  tokensEstimate: tokens, imports: [], missingImports: [], description: nil, modified: nil, warnings: [])
        }
        var inv = Inventory()
        inv.instructionFiles = [record(.userGeminiMd, "/h/.gemini/GEMINI.md", project: nil, tokens: 300),
                                record(.geminiMd, "/w/p/GEMINI.md", project: "/w/p", tokens: 500),
                                record(.agentsMd, "/w/p/AGENTS.md", project: "/w/p", tokens: 200),
                                record(.antigravityRule, "/w/p/.agents/rules/style.md", project: "/w/p", tokens: 50),
                                record(.antigravityRule, "/w/p/.agents/rules/docs.md", project: "/w/p", tokens: 70, policy: .agentDecides),
                                record(.geminiMd, "/w/other/GEMINI.md", project: "/w/other", tokens: 999)]
        var cache = ContextForecaster.FileTokenCache()
        let items = ContextForecaster.projectItems(agent: .antigravity, project: "/w/p", inv: inv, bench: [:], claude: ClaudeConfig(), codex: CodexConfig(),
                                                   claudeWindow: 200_000, cache: &cache).items
        let charged = items.filter { !$0.deferred && ($0.category == .instructions || $0.category == .rules) }.map(\.tokens).reduce(0, +)
        #expect(charged == 300 + 500 + 200 + 50)
        #expect(items.contains { $0.deferred && $0.tokens == 70 })
        #expect(!items.contains { $0.tokens == 999 })
        #expect(ContextForecaster.defaultBaseline[.antigravity] == 15_000)
    }

    /// A skill is a line `- name (path): description`, and a workflow `- /name (path): description` — the language
    /// server's "Here is the current list of workflows" template. A workflow used to cost nothing.
    @Test func theSkillListingIsChargedAsAntigravityWritesItWorkflowsIncluded() {
        var inv = Inventory()
        let folder = "/h/.gemini/config/skills", name = "release-train"
        let skill = SkillRecord(agent: .antigravity, scope: .user, visibleTo: [.antigravity], projectPath: nil, pluginId: nil, name: name,
                                directoryName: name, description: "Does \(name).", whenToUse: nil,
                                path: "\(folder)/\(name)", skillFilePath: "\(folder)/\(name)/SKILL.md",
                                directoryBytes: 0, fileCount: 1, skillFileBytes: 0, bodyTokensEstimate: 0,
                                descriptionTokensEstimate: 0, frontmatter: [:], disableModelInvocation: false,
                                userInvocable: true, allowedTools: [], model: nil, contextMode: nil, paths: [],
                                scriptFiles: [], binaryFiles: [], isSymlink: false, symlinkTarget: nil, isGitRepo: false,
                                gitRemote: nil, hasHashManifest: false, contentHash: name, modified: nil,
                                usageCount: 0, lastUsed: nil, enabledState: .enabled, issues: [],
                                security: SecuritySummary(), frontmatterError: nil)
        inv.skills = [skill]
        inv.commands = [CommandRecord(agent: .antigravity, scope: .user, projectPath: nil, pluginId: nil, kind: .antigravityWorkflow, name: "ship",
                                      description: "Ships it.", argumentHint: nil, path: "/h/.gemini/config/global_workflows/ship.md",
                                      bytes: 0, tokensEstimate: 0, modified: nil, usageCount: 0)]
        var cache = ContextForecaster.FileTokenCache()
        let items = ContextForecaster.projectItems(agent: .antigravity, project: "/w/p", inv: inv, bench: [:], claude: ClaudeConfig(), codex: CodexConfig(),
                                                   claudeWindow: 200_000, cache: &cache).items.filter { $0.category == .skills }
        let line = "- release-train (/h/.gemini/config/skills/release-train/SKILL.md): Does release-train.\n"
        let workflow = "- /ship (/h/.gemini/config/global_workflows/ship.md): Ships it.\n"
        #expect(items.map(\.label) == ["release-train", "/ship"])
        #expect(items.first?.tokens == Int(Double(line.count) / ContextForecaster.charsPerToken))
        #expect(items.last?.tokens == Int(Double(workflow.count) / ContextForecaster.charsPerToken))
    }
}

// MARK: - State written before Antigravity took Gemini CLI's place

@Suite(.sandboxedWrites)
struct RetiredAgentStateTests {
    /// A review of a finding about Gemini CLI does not make every other review undecodable.
    @Test func aReviewNamingGeminiStillDecodesWithTheRest() async throws {
        let json = #"""
        {"a":{"severity":"medium","reviewedAt":"2026-10-01T10:00:00Z","agent":"gemini","paths":["/x"]},
         "b":{"severity":"low","reviewedAt":"2026-10-01T10:00:00Z","agent":"claude"}}
        """#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let reviews = try decoder.decode([String: FindingReview].self, from: Data(json.utf8))
        #expect(reviews["a"]?.agent == nil && reviews["a"]?.paths == ["/x"])
        #expect(reviews["b"]?.agent == .claude)
        let file = TestSandbox.tempDirectory("retired-reviews").appending(path: "finding-reviews-v1.json")
        try Data(json.utf8).write(to: file)
        #expect(await FindingReviewStore(file: file).load().count == 2)
    }

    /// A fix the ledger recorded for Gemini CLI keeps its row and its Undo; a removed span of it is the only one lost.
    @Test func aLedgerRowNamingGeminiStillDecodes() throws {
        let row = #"""
        {"id":"r1","appliedAt":0,"fixID":"f","fixLabel":"Fix","agent":"gemini","writes":[],
         "removedSessions":[{"agent":"gemini","start":0,"end":60},{"agent":"claude","start":0,"end":60}]}
        """#
        let record = try JSONDecoder().decode(FixRecord.self, from: Data(row.utf8))
        #expect(record.agent == nil)
        #expect(record.removedSessions?.map(\.agent) == [.claude])
    }
}


extension AntigravityFixture {
    /// CLI 1.5.21's lazy MCP dispatch, matching the real 140.2.6 Any and metadata 4.3 layout.
    static func mcpStep(tool: String, result: String, server: String = "memopier", raw: Bool = true,
                        display: String? = nil, status: Int = 3, type: Int = 132,
                        envelopeServer: String? = nil, typeURL: String = "type.googleapis.com/exa.cortex.core.tools.McpTool") -> EditStep {
        var payload = ProtoWriter()
        payload.message(140) { generic in
            generic.message(2) { output in
                output.string(1, display ?? "Created At: 2026-12-01T06:31:14-05:00\nCompleted At: 2026-12-01T06:31:17-05:00\n" + result)
                if raw {
                    output.message(6) { envelope in
                        envelope.string(1, typeURL)
                        envelope.message(2) { mcp in
                            mcp.string(1, envelopeServer ?? server)
                            mcp.message(2) { $0.string(2, tool) }
                            mcp.string(3, result)
                        }
                    }
                }
            }
        }
        return EditStep(tool: "call_mcp_tool", arguments: ["ServerName": server, "ToolName": tool,
            "Arguments": ["query": "PRIVATE_MCP_QUERY", "prompt": "PRIVATE_MCP_PROMPT", "refs": ["mem_aabbccdd@2", "PRIVATE_INVALID_REF"]]],
            status: status, type: type, payload: payload)
    }
}

extension AntigravityConversationTests {
    @Test func wrappedAndDirectMCPCallsReachTheConfiguredServer() throws {
        let root = TestSandbox.tempDirectory("ag-mcp-usage")
        let db = try AntigravityFixture.conversation("tools", in: root, requests: [.init(input: 10)], edits: [
            AntigravityFixture.mcpStep(tool: "read", result: "done", server: "team_tools"),
            AntigravityFixture.mcpStep(tool: "read", result: "failed", server: "team_tools", status: 7),
            .init(tool: "mcp_team_tools_search", arguments: [:], type: 38),
            .init(tool: "call_mcp_tool", arguments: ["ToolName": "unscoped"], type: 132)
        ])
        let record = try #require(AntigravityConversations.parse(source(db), projects: [:]).record)
        #expect(record.toolCalls == ["mcp__team_tools__read": 2, "mcp_team_tools_search": 1, "call_mcp_tool": 1])
        #expect(record.toolErrors == ["mcp__team_tools__read": 1])
        var index = SessionIndex()
        index.sessions = [record]
        var inventory = Inventory()
        inventory.mcpServers = ["team", "team_tools"].map {
            MCPScanner.record(name: $0, fields: MCPFields(json: ["command": "srv"]), agent: .antigravity, scope: .user,
                projectPath: nil, pluginId: nil, sourceFile: "/fixture/mcp_config.json", enabled: true, enabledReason: nil)
        }
        let usage = UsageAggregator.aggregate(sessions: index, inventory: inventory,
            claude: ClaudeConfig(home: root, userSettingsPath: "", userSettings: [:]))
        let servers = UsageAggregator.apply(usage: usage, to: inventory).mcpServers
        #expect(servers.map(\.usageCount) == [0, 3])
        #expect(servers.map(\.errorCount) == [0, 1])
    }

    @Test func nativeMcpRecallCanReadItsTypedInvocationWithoutDispatchMetadata() throws {
        let root = TestSandbox.tempDirectory("ag-native-recall")
        var payload = ProtoWriter()
        payload.message(47) { mcp in
            mcp.string(1, "memopier")
            mcp.message(2) { invocation in
                invocation.string(2, "recall")
                invocation.string(3, #"{"query":"NATIVE_PRIVATE_QUERY"}"#)
            }
        }
        let db = try AntigravityFixture.conversation("native", in: root, requests: [.init(input: 1)],
            edits: [.init(tool: "native-tool", arguments: [:], type: 38, payload: payload)])
        let record = try #require(AntigravityConversations.parse(source(db), projects: [:]).record)
        let call = try #require(record.memoryCalls?.first)
        #expect(call.tool == "recall")
        #expect(MemoryActivityReader.queries(for: record) == [call.id: "NATIVE_PRIVATE_QUERY"])
        #expect(!String(decoding: try JSONEncoder().encode(record), as: UTF8.self).contains("NATIVE_PRIVATE_QUERY"))
    }

    @Test func lazyMcpToolsTravelThroughDatabaseDiagnosticsAndMemoryActivity() throws {
        let root = TestSandbox.tempDirectory("ag-lazy-mcp")
        let recall = "1 project memory for \"q\":\n- mem_aabbccdd@2 · fact · codex · 2026-11-10\n  PRIVATE_MEMORY_BODY\nVerify before relying on these; expand(refs) shows details and evidence."
        let db = try AntigravityFixture.conversation("lazy", in: root, requests: [.init(input: 10)], edits: [
            AntigravityFixture.mcpStep(tool: "recall", result: recall),
            AntigravityFixture.mcpStep(tool: "expand", result: "mem_aabbccdd@2\nPRIVATE_MEMORY_BODY"),
            AntigravityFixture.mcpStep(tool: "remember", result: "Saved mem_aabbccdd@2. PRIVATE_MEMORY_BODY"),
            AntigravityFixture.mcpStep(tool: "recall", result: recall, raw: false, status: 7),
            // An error need not retain a payload; metadata still proves a call, never a successful read.
            .init(tool: "call_mcp_tool", arguments: ["ServerName": "memopier", "ToolName": "pickup"], status: 7, type: 132),
            // Variations in host step type must not discard matching bounded diagnostic payloads.
            AntigravityFixture.mcpStep(tool: "remember", result: "Already remembered as mem_aabbccdd@2.", type: 133),
            AntigravityFixture.mcpStep(tool: "recall", result: recall, server: "other"),
            AntigravityFixture.mcpStep(tool: "recall", result: recall, server: "other", raw: false),
            AntigravityFixture.mcpStep(tool: "recall", result: recall, envelopeServer: "other"),
            AntigravityFixture.mcpStep(tool: "recall", result: recall, typeURL: "type.googleapis.com/other.Tool")
        ])
        let record = try #require(AntigravityConversations.parse(.init(file: db, product: "antigravity-cli"), projects: [:]).record)
        #expect(record.memoryCalls?.map(\.tool) == ["recall", "expand", "remember", "recall", "pickup", "remember"])
        #expect(record.memoryCalls?.map(\.outcome) == ["strong", "found", "saved", "error", "unknown", "duplicate"])
        #expect(record.memoryCalls?.first?.expandedLater == true)
        #expect(record.memoryCalls?[1].returned == ["mem_aabbccdd@2"])
        #expect(record.memoryDelivery?.toolsListed == true)
        let recallIDs = (record.memoryCalls ?? []).filter { $0.tool == "recall" }.map(\.id)
        #expect(MemoryActivityReader.queries(for: record) == Dictionary(uniqueKeysWithValues: recallIDs.map { ($0, "PRIVATE_MCP_QUERY") }))
        let cache = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        for secret in ["PRIVATE_MCP_QUERY", "PRIVATE_MCP_PROMPT", "PRIVATE_MEMORY_BODY", "PRIVATE_INVALID_REF"] {
            #expect(!cache.contains(secret))
        }
    }
}

@Suite(.sandboxedWrites)
struct AntigravityCurrentFileToolsTests {
    @Test func currentGenericToolsKeepShapesStatusesAndLocations() throws {
        let root = TestSandbox.tempDirectory("ag-current-file-tools")
        let shapes: [(String, [String: Any], Int)] = [
            ("edit_file", ["Path": "/work/ag/one.txt", "Target": "old", "Replacement": "new"], 1),
            ("edit_file", ["Path": "/work/ag/many.txt", "Edits": [["Target": "a", "Replacement": "b"], ["Target": "c", "Replacement": "d"]]], 2),
            ("write_file", ["Path": "/work/ag/write.txt", "Content": "one\ntwo\n", "Overwrite": true], 1),
            ("write_file", ["Path": "/Users/test/.gemini/antigravity/brain/c1/plan.md", "Content": "plan\n", "Overwrite": false,
                            "ArtifactMetadata": ["Summary": "plan", "UserFacing": true, "RequestFeedback": false]], 0),
            ("write_to_file", ["TargetFile": "/work/ag/old.txt", "CodeContent": "old\n", "Overwrite": false], 0)
        ]
        for status in [3, 7, 6, 4, 12, 5] {
            let edits = shapes.map { AntigravityFixture.EditStep(tool: $0.0, arguments: $0.1, status: status, type: 132, payload: nil) }
            let db = try AntigravityFixture.conversation("status-\(status)", in: root, requests: [.init(input: 10)], edits: edits)
            let source = AntigravityConversations.Source(file: db, product: "antigravity-cli", summary: nil)
            let facts = try #require(try AntigravityEdits.stepFacts(path: db.path).get())
            let rows = SQLite.query(path: db.path, sql: "SELECT idx, step_type, metadata FROM steps ORDER BY idx")
            let trajectory = SQLite.query(path: db.path, sql: "SELECT data FROM trajectory_metadata_blob LIMIT 1").first?["data"] as? Data
            let record = try #require(AntigravityConversations.record(source, generations: [], steps: rows, trajectory: trajectory, firstInput: nil,
                projects: [:], stepFacts: facts, home: "/Users/test", agentHomes: ["/Users/test/.gemini/antigravity"]))
            let files = try #require(record.fileEdits)
            if status == 5 {
                #expect(files.isEmpty, "CLEARED establishes neither an edit nor a failure")
                continue
            }
            #expect(files.count == shapes.count)
            for (_, args, edits) in shapes {
                let path = (args["Path"] ?? args["TargetFile"]) as! String
                let tally = try #require(files[path])
                if status == 3 {
                    #expect(tally.wasChanged && tally.edits == edits && tally.creates == (edits == 0 ? 1 : 0))
                    if edits == 0 {
                        #expect(tally.linesKnown && tally.createdLines == 1 && tally.linesAdded == 0 && tally.linesRemoved == 0)
                    } else {
                        #expect(!tally.linesKnown && tally.linesAdded == 0 && tally.linesRemoved == 0)
                    }
                } else {
                    #expect(tally.failed == 1 && !tally.wasChanged)
                }
            }
            #expect(files["/Users/test/.gemini/antigravity/brain/c1/plan.md"]?.place == .agentHome)
            #expect(record.unverifiedFileTools == nil)
        }
    }

    private func genericEdit(kind: Int = 3, type: String = "type.googleapis.com/exa.cortex.core.tools.FileEdit",
                             additions: Int = 1, malformedLine: Bool = false, rejected: Bool = false) -> ProtoWriter {
        var payload = ProtoWriter()
        payload.message(140) { generic in
            generic.message(2) { result in
                result.message(6) { any in
                    any.string(1, type)
                    any.message(2) { edit in
                        edit.int(1, kind)
                        edit.message(3) { diff in
                            diff.message(3) { unified in
                                if malformedLine { unified.data(3, [0xff]) }
                                else {
                                    unified.message(3) { $0.int(2, 1); $0.string(1, "new") }
                                    unified.message(3) { $0.int(2, 2); $0.string(1, "old") }
                                }
                            }
                        }
                        edit.message(4) { $0.int(1, additions); $0.int(2, 1) }
                        if rejected { edit.int(7, 2) }
                    }
                }
            }
        }
        return payload
    }

    @Test func verifiedGenericResultsSupplyDiffsAndCreationWithoutTrustingMalformedCounts() throws {
        let applied = try #require(AntigravityEdits.outcome(payload: Data(genericEdit().bytes)))
        #expect(applied.applied && !applied.created && applied.lines == .init(added: 1, removed: 1))
        #expect(AntigravityEdits.outcome(payload: Data(genericEdit(kind: 1).bytes))?.created == true)
        #expect(AntigravityEdits.outcome(payload: Data(genericEdit(kind: 99).bytes)) == nil)
        #expect(AntigravityEdits.outcome(payload: Data(genericEdit(type: "unknown.FileEdit").bytes)) == nil)
        #expect(AntigravityEdits.outcome(payload: Data(genericEdit(additions: 42).bytes))?.lines == nil)
        #expect(AntigravityEdits.outcome(payload: Data(genericEdit(malformedLine: true).bytes))?.lines == nil)
        #expect(AntigravityEdits.outcome(payload: Data(genericEdit(rejected: true).bytes))?.rejected == true)
        let root = TestSandbox.tempDirectory("ag-generic-outcome")
        let db = try AntigravityFixture.conversation("outcomes", in: root, requests: [.init(input: 10)], edits: [
            .init(tool: "edit_file", arguments: ["Path": "/work/ag/a.txt", "Target": "old", "Replacement": "new"], type: 132, payload: genericEdit()),
            .init(tool: "write_file", arguments: ["Path": "/work/ag/b.txt", "Content": "new\n", "Overwrite": true], type: 132, payload: genericEdit(kind: 1)),
            .init(tool: "patch_file", arguments: ["Path": "/work/ag/c.txt", "Patch": "diff"], type: 132, payload: genericEdit())
        ])
        let record = try #require(AntigravityConversations.parseDatabase(.init(file: db, product: "antigravity-cli", summary: nil), projects: [:]).record)
        #expect(record.fileEdits?["/work/ag/a.txt"]?.linesAdded == 1 && record.fileEdits?["/work/ag/a.txt"]?.linesRemoved == 1)
        #expect(record.fileEdits?["/work/ag/a.txt"]?.linesKnown == true)
        #expect(record.fileEdits?["/work/ag/b.txt"]?.creates == 1 && record.fileEdits?["/work/ag/b.txt"]?.createdLines == 1)
        #expect(record.fileEdits?["/work/ag/c.txt"]?.linesKnown == false, "an inferred tool never gets verified line counts")
    }

    @Test func aWriteOnlyClaimsCreationWhenExistingFilesWouldFail() throws {
        func tally(_ extra: [String: Any]) throws -> FileEditTally {
            let base: [String: Any] = ["Path": "/work/ag/a.txt", "Content": "one\ntwo\n"]
            let args = base.merging(extra) { _, new in new }
            let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
            return try #require(AntigravityEdits.change(tool: "write_file", arguments: json, status: 3, outcome: nil)?.tally)
        }
        let created = try tally(["Overwrite": false])
        #expect(created.creates == 1 && created.createdLines == 2 && created.linesKnown)
        #expect(HandoffCopy.lines(created) == "+2")
        let createdNoAppend = try tally(["Overwrite": false, "Append": false])
        #expect(createdNoAppend.creates == 1 && createdNoAppend.createdLines == 2 && createdNoAppend.linesKnown)
        let createdEmpty = try tally(["Overwrite": false, "Content": ""])
        #expect(createdEmpty.creates == 1 && createdEmpty.createdLines == 0 && createdEmpty.linesKnown)
        let missingContent = try #require(AntigravityEdits.change(tool: "write_file",
                                                                  arguments: "{\"Path\":\"/work/ag/a.txt\",\"Overwrite\":false}",
                                                                  status: 3, outcome: nil)?.tally)
        #expect(missingContent.creates == 0 && missingContent.edits == 1 && !missingContent.linesKnown)
        let edits: [[String: Any]] = [[:], ["Overwrite": true], ["Overwrite": false, "Append": true],
            ["Overwrite": 0], ["Overwrite": 1], ["Overwrite": false, "Append": 0],
            ["Overwrite": false, "Append": 1], ["Overwrite": false, "Append": NSNull()]]
        for args in edits {
            let t = try tally(args)
            #expect(t.creates == 0 && t.edits == 1 && !t.linesKnown)
        }
        let empty = "{\"Path\":\"/work/ag/a.txt\",\"Edits\":[]}"
        #expect(AntigravityEdits.change(tool: "edit_file", arguments: empty, status: 3, outcome: nil)?.tally.edits == 1)
    }

    @Test func unknownEditToolsAreInferredButReadersCommandsAndMCPAreNot() throws {
        for key in ["Path", "TargetFile", "AbsolutePath", "FilePath", "file_path", "path"] {
            let args = String(decoding: try JSONSerialization.data(withJSONObject: [key: "/work/ag/a.txt", "Patch": "diff"]), as: UTF8.self)
            let t = try #require(AntigravityEdits.change(tool: "patch_file", arguments: args, status: 3, outcome: nil)?.tally)
            #expect(t.edits == 1 && !t.linesKnown)
            for status in [7, 6, 4, 12, 5, 2] {
                #expect(AntigravityEdits.change(tool: "patch_file", arguments: args, status: status, outcome: nil) == nil)
            }
            for name in ["read_file", "run_command", "grep_search", "call_mcp_tool", "mcp__files__patch", "mcp_files_patch", "mcp:files:patch"] {
                #expect(AntigravityEdits.change(tool: name, arguments: args, status: 3, outcome: nil) == nil)
            }
        }
        for args in ["{\"Path\":\"/work/ag/a.txt\"}", "{\"Path\":\"relative.txt\",\"Patch\":\"diff\"}"] {
            #expect(AntigravityEdits.change(tool: "patch_file", arguments: args, status: 3, outcome: nil) == nil)
        }
        let root = TestSandbox.tempDirectory("ag-inferred-tool")
        let db = try AntigravityFixture.conversation("inferred", in: root, requests: [.init(input: 10)], edits: [
            .init(tool: "patch_file", arguments: ["Path": "/work/ag/a.txt", "Patch": "diff"], type: 132, payload: nil),
            .init(tool: "patch_file", arguments: ["Path": "/work/ag/b.txt", "Patch": "diff"], type: 132, payload: nil)
        ])
        let record = try #require(AntigravityConversations.parseDatabase(.init(file: db, product: "antigravity-cli", summary: nil), projects: [:]).record)
        #expect(record.filesChanged == 2 && record.unverifiedFileTools == ["patch_file"])
        let encoded = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(SessionRecord.self, from: encoded).unverifiedFileTools == ["patch_file"])
        var old = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        old.removeValue(forKey: "unverifiedFileTools")
        old.removeValue(forKey: "fileEditsUnread")
        let decoded = try JSONDecoder().decode(SessionRecord.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(decoded.unverifiedFileTools == nil && decoded.fileEditsUnread == nil)
        #expect(AntigravityConversations.fingerprint(.init(file: db, product: "antigravity-cli", summary: nil)).contains("diagnostics3-edits2"))
    }

    @Test func doctorAttributesAntigravityMissingIncludesToAntigravity() async throws {
        let dir = TestSandbox.tempDirectory("ag-missing-includes")
        let gemini = dir.appending(path: "GEMINI.md")
        try "See @[Guide](absent.md)".write(to: gemini, atomically: true, encoding: .utf8)
        let record = try #require(InstructionScanner.record(gemini, kind: .geminiMd, loadedBy: [.antigravity], projectPath: dir.path))
        var inv = Inventory()
        inv.instructionFiles = [record]
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport())
        let finding = try #require(findings.first { $0.id == "context.imports.\(record.path)" })
        #expect(finding.agent == .antigravity)
        #expect(finding.detail.contains("Antigravity"))
        #expect(!finding.detail.contains("Claude Code"))
    }

    @Test func antigravityDeclarationRootsCoversAllWorkspaceRoots() throws {
        let root = TestSandbox.tempDirectory("ag-decl-roots")
        let home = root.appending(path: "home")
        let project = root.appending(path: "proj")
        let roots = InventoryScanner.antigravityDeclarationRoots(home: home, projects: [project.path])
        let projectFolders = roots.filter { $0.1 == project.path }.map { $0.0.lastPathComponent }
        #expect(projectFolders == [".agents", ".agent", "_agents", "_agent"])

        // Verify declarations placed under `.agent/` resolve properly too.
        let skillDir = project.appending(path: "lib/helper")
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project.appending(path: ".agent"), withIntermediateDirectories: true)
        let declFile = project.appending(path: ".agent/skills.json")
        try #"{"entries":[{"path":"lib"}]}"#.write(to: declFile, atomically: true, encoding: .utf8)
        let parsed = AntigravityDeclarations.read(declFile, project: project.path)
        #expect(parsed.directories.map(\.lastPathComponent) == ["helper"])
    }

    @Test func recordWordsFallsBackOnLegacyDatabasesWithoutErrorDetails() throws {
        let root = TestSandbox.tempDirectory("ag-legacy-record-words")
        let db = root.appending(path: "conversations/legacy.db")
        let meta = AntigravityFixture.stepMetadata(created: Date(timeIntervalSince1970: 1_800_000_000), completed: nil,
                                                   tool: "run_command", arguments: ["CommandLine": "echo hi", "Cwd": "/work/ag"])
        try AntigravityFixture.exec(db, """
            CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer, metadata blob);
            INSERT INTO steps (idx, step_type, metadata) VALUES (0, 132, X'\(meta.hex)');
            """)
        var session = MemoryActivityTests().session("legacy", agent: .antigravity)
        session.transcriptPath = db.path
        let words = AntigravityDiagnostics.recordWords(session, positions: [1])
        #expect(!words.unreadable)
        #expect(words.commands[1] == ["echo hi"])
        #expect(words.cwds[1] == "/work/ag")
    }

    @Test func recordWordsRecoversStepPayloadErrorsLegacyCommandsAndCompletedTimestamps() throws {
        let root = TestSandbox.tempDirectory("ag-record-words-payload")
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let errorAt = created.addingTimeInterval(15)
        let cmdCreated = created.addingTimeInterval(20)
        let cmdCompleted = created.addingTimeInterval(25)
        let db = try AntigravityFixture.conversation("payload-words", in: root, requests: [.init(input: 10, output: 2)], created: created)

        // step idx=2 (position 3): step_type=17 error stored only in step_payload field 24.3, with completed timestamp (8).
        var errMeta = ProtoWriter()
        errMeta.timestamp(1, created.addingTimeInterval(10))
        errMeta.timestamp(8, errorAt)
        var errPayload = ProtoWriter()
        errPayload.message(24) { $0.message(3) { $0.string(1, "Individual quota reached. Resets in 4h34m12s.") } }

        // step idx=3 (position 4): legacy step_type=21 run_command whose CommandLine is only in step_payload field 28.23.
        let cmdMeta = AntigravityFixture.stepMetadata(created: cmdCreated, completed: cmdCompleted, tool: "run_command", arguments: [:])
        var cmdPayload = ProtoWriter()
        cmdPayload.message(28) { $0.string(23, "git status --short") }

        try AntigravityFixture.exec(db, """
            INSERT INTO steps (idx, step_type, status, metadata, error_details, step_payload)
              VALUES (2, 17, 3, X'\(errMeta.hex)', NULL, X'\(errPayload.hex)');
            INSERT INTO steps (idx, step_type, status, metadata, error_details, step_payload)
              VALUES (3, 21, 3, X'\(cmdMeta.hex)', NULL, X'\(cmdPayload.hex)');
            """)
        let record = try #require(AntigravityConversations.parseDatabase(.init(file: db, product: "antigravity-cli", summary: nil), projects: [:]).record)
        let words = AntigravityDiagnostics.recordWords(record, positions: [3, 4])
        #expect(!words.unreadable)
        #expect(words.sentences[3] == "Individual quota reached. Resets in 4h34m12s.")
        #expect(words.times[3] == errorAt)
        #expect(words.commands[4] == ["git status --short"])
        #expect(words.times[4] == cmdCompleted)

        // Legacy schema without `error_details` column but with `step_payload` still recovers field 24.3 errors.
        let legacyDB = root.appending(path: "conversations/legacy-payload.db")
        try AntigravityFixture.exec(legacyDB, """
            CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer, metadata blob, step_payload blob);
            INSERT INTO steps (idx, step_type, metadata, step_payload) VALUES (0, 17, X'\(errMeta.hex)', X'\(errPayload.hex)');
            """)
        var legacySession = MemoryActivityTests().session("legacy-payload", agent: .antigravity)
        legacySession.transcriptPath = legacyDB.path
        let legacyWords = AntigravityDiagnostics.recordWords(legacySession, positions: [1])
        #expect(!legacyWords.unreadable)
        #expect(legacyWords.sentences[1] == "Individual quota reached. Resets in 4h34m12s.")
        #expect(legacyWords.times[1] == errorAt)
    }

    @Test func lastWordsHandlesPbByteLimitEmptyLogAndPartialDbFailure() throws {
        let root = TestSandbox.tempDirectory("ag-lastwords-states")
        // 1. `.pb` with transcript hitting byteLimit before finding speech: notRead, NOT unreadable.
        let pbLimited = try AntigravityFixture.encrypted("pb-limit", in: root)
        let pad = String(repeating: "x", count: 4_000)
        try AntigravityFixture.transcript("pb-limit", in: root, lines: [
            ["step_index": 0, "source": "USER", "type": "USER_INPUT", "content": "Early prompt"],
            ["step_index": 1, "source": "SYSTEM", "type": "TOOL_RESULT", "content": pad]
        ])
        let limited = AntigravityDiagnostics.lastWords(pbLimited.path, limit: 512)
        #expect(!limited.unreadable)
        #expect(limited.promptNotRead && limited.replyNotRead)

        // 2. `.pb` with empty/tool-only transcript that reached start cleanly: NOT unreadable.
        let pbEmpty = try AntigravityFixture.encrypted("pb-empty", in: root)
        try AntigravityFixture.transcript("pb-empty", in: root, lines: [
            ["step_index": 0, "source": "SYSTEM", "type": "TOOL_RESULT", "content": "system only"]
        ])
        let empty = AntigravityDiagnostics.lastWords(pbEmpty.path, limit: 4_096)
        #expect(!empty.unreadable && empty.prompt == nil && empty.reply == nil)

        // 3. `.db` with transcript supplying prompt while SQLite read fails for reply: keep prompt, set replyNotRead, NOT unreadable.
        let brokenDB = root.appending(path: "conversations/partial-db.db")
        try FileManager.default.createDirectory(at: brokenDB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a sqlite file".utf8).write(to: brokenDB)
        try AntigravityFixture.transcript("partial-db", in: root, lines: [
            ["step_index": 0, "source": "USER", "type": "USER_INPUT", "content": "Only prompt in log"]
        ])
        let partial = AntigravityDiagnostics.lastWords(brokenDB.path, limit: 4_096)
        #expect(partial.prompt?.text == "Only prompt in log")
        #expect(partial.reply == nil && partial.replyNotRead)
        #expect(!partial.unreadable)
    }

    @Test func liveReaderGatesStaleIndexEndingsSetsFinishedAndPreservesPreview() throws {
        let root = TestSandbox.tempDirectory("ag-live-reader").appending(path: "antigravity-cli")
        let t1 = Date(timeIntervalSince1970: 1_800_000_000)
        let t2 = t1.addingTimeInterval(600)
        let db = try AntigravityFixture.conversation("live-1", in: root, requests: [.init(input: 40, output: 10)])
        try AntigravityFixture.summaries(in: root, [.init(id: "live-1", title: "", preview: "Investigate cache bug", modified: t2)])
        let presence = root.appending(path: "presence/live-1.lock")
        try FileManager.default.createDirectory(at: presence.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: presence)
        let handle = try FileHandle(forReadingFrom: presence)
        defer { try? handle.close() }
        let process = LiveProcess(pid: getpid(), ppid: 1, cpuPercent: 0, rssBytes: 0, elapsedSeconds: 20,
                                  command: "agy", executable: "/test/agy", agent: .antigravity, role: .agent,
                                  children: [], depth: 0)

        // Stale error ending from t1 (before turn 2's lastUserInput at t2) must not bleed onto turn 2.
        var staleRecord = try #require(AntigravityConversations.parseDatabase(.init(file: db, product: "antigravity-cli", summary: nil), projects: [:]).record)
        staleRecord.lastPromptAt = t1.addingTimeInterval(-30)
        staleRecord.lastTurnStartedAt = nil
        staleRecord.endings = [TurnEnding(kind: .error, message: "old error", at: t1, record: 100, turnStartedAt: t1.addingTimeInterval(-30))]
        #expect(staleRecord.lastTurnEnding?.kind == .error)
        var staleIndex = SessionIndex(); staleIndex.sessions = [staleRecord]
        var reader = AntigravityLiveReader()
        let liveStale = try #require(reader.sessions(roots: [root], processes: [process], index: staleIndex).first)
        #expect(liveStale.name == "Investigate cache bug")
        #expect(liveStale.turn?.problem == nil)
        #expect(liveStale.turn?.interrupted == false)
        #expect(liveStale.turn?.finished == nil)

        // Current finished ending at t2 sets LiveTurn.finished == true.
        var doneRecord = staleRecord
        doneRecord.endings = []
        doneRecord.finishedEnding = TurnEnding(kind: .finished, message: nil, at: t2, record: 101, turnStartedAt: t2.addingTimeInterval(-10))
        #expect(doneRecord.lastTurnEnding?.kind == .finished)
        var doneIndex = SessionIndex(); doneIndex.sessions = [doneRecord]
        let liveDone = try #require(reader.sessions(roots: [root], processes: [process], index: doneIndex).first)
        #expect(liveDone.turn?.finished == true)
        #expect(liveDone.turn?.problem == nil)
    }
}
