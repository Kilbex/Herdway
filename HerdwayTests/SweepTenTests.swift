import Testing
import Foundation
@testable import Herdway

/// Regressions for the defects found in the 2026-09-15 bug sweep. Each one was confirmed to fail without its
/// fix; where the defect is a disagreement with an agent, the expected values come from that agent's own code
/// rather than from a reading of it.

// MARK: - Claude Code's transcript folder name for a long or non-BMP project path

/// `ClaudeConfig.projectDirectoryName` mapped a project path to its folder under `~/.claude/projects` one Swift
/// `Character` at a time, and never shortened the result. Claude Code 2.1.272's own rule (`sk` in its bundled
/// source) is different in two ways:
///
/// * it replaces `[^a-zA-Z0-9]` per **UTF-16 code unit** — a JavaScript regex without the `u` flag — so an
///   emoji is two dashes, and a decomposed accent keeps its base letter (`e` + U+0301 is `e-`, not `-`);
/// * a name longer than 200 characters is cut to 200 and suffixed with `-` and the base-36 magnitude of a
///   32-bit string hash of the *original* path (`(h << 5) - h + charCode | 0`), which keeps the folder under
///   the file system's 255-byte name limit.
///
/// Both call sites then name a folder that does not exist: the Live Runtime card reads a running session's
/// context from `projects/<name>/<session>.jsonl` and showed none, and the inventory reads each project's
/// `memory/MEMORY.md` from the same folder, so that project's auto memory was missing from its startup
/// context. The expected strings below were printed by running the vendor's three functions verbatim in Node.
@Suite(.sandboxedWrites)
struct SweepTenProjectDirectoryNameTests {
    private let name = ClaudeConfig.projectDirectoryName(for:)

    @Test func aNameOverTwoHundredCharactersIsCutAndHashedTheWayClaudeCodeCutsIt() {
        // 10 + 191 = 201 characters: one over. This path's hash is negative, so the suffix is its magnitude.
        let path = "/Users/me/" + String(repeating: "a", count: 191)
        #expect(name(path) == "-Users-me-" + String(repeating: "a", count: 190) + "-yc9sn4")

        let nested = "/Users/me/" + String(repeating: "deeply/nested/", count: 20) + "app"
        let expected = String(String(nested.map { $0.isLetter ? $0 : "-" }).prefix(200)) + "-yigx4o"
        #expect(name(nested) == expected)
        #expect(name(nested).count == 207)
    }

    @Test func exactlyTwoHundredCharactersIsLeftWhole() {
        let path = "/Users/me/" + String(repeating: "a", count: 190)
        #expect(name(path) == "-Users-me-" + String(repeating: "a", count: 190))
    }

    @Test func eachUTF16CodeUnitIsReplacedOnItsOwn() {
        #expect(name("/Users/me/🚀proj") == "-Users-me---proj")          // a surrogate pair is two units
        #expect(name("/Users/me/cafe\u{301}") == "-Users-me-cafe-")      // NFD: the base letter is ASCII
    }

    /// Everything that was already right stays right.
    @Test func asciiAndBMPPathsAreUnchanged() {
        #expect(name("/Users/me/Desktop/project") == "-Users-me-Desktop-project")
        #expect(name("/Users/me/café") == "-Users-me-caf-")                 // NFC: one unit, one dash
        #expect(name("/Users/me/中文/项目") == "-Users-me------")
        #expect(name("/Users/me/my_app.v2") == "-Users-me-my-app-v2")
    }
}

// MARK: - A spawned Codex thread written under one timestamp

/// Two rules in `CodexSessions.indexed` combined to book 14.0 billion input tokens that no request spent — 43 %
/// of every Codex token in this Mac's session cache (2026-09-14), and $9,863 of the $16,074 the Overview's
/// 30-day Codex cost tile added up.
///
/// **The replay prefix was found by timestamp alone.** A legacy-mode child replays its parent's counters into
/// its own rollout, and `replayBaseline` took every `token_count` stamped within two seconds of
/// `session_meta` as that replay. 330 of this Mac's spawned threads (2026-08-19 to 08-21) are written with a
/// single timestamp on every line — the replay, the child's own developer prompt and `turn_context`, its
/// inter-agent messages and all of its own counters — so the rule took the child's *whole* run for replay and
/// its usage came out as zero. 113 of them start with a real replay (their first counter is one of the
/// parent's); 217 replay nothing at all and start from their own first request.
///
/// **A zero was then replaced with `tokens_used`.** `if usage.total == 0 && t.tokensUsed > 0` stood in for a
/// rollout with no counter to read, but it also fired on a counter that had been read and netted to zero, and
/// `tokens_used` is the thread's final cumulative total — replayed parent history included — booked as
/// *uncached* input. One child spawned at a parent's 207M-token mark was charged 219M; its parent's own record
/// is 214M, and the 17 such children under it added 1.9B to its spawned-run total.
///
/// The child's own conversation begins at its first `inter_agent_communication_metadata` record. On the 645
/// other spawned threads here, whose timestamps do separate the two, the counters before that record are
/// exactly the ones the two-second window takes (645 of 645); on the 330, they are exactly the prefix that
/// matches the parent's own counters wherever the parent's rollout holds them (268 of 330).
@Suite(.sandboxedWrites)
struct SweepTenCodexSingleTimestampChildTests {
    /// Every line of the real files carries this one stamp; `session_meta`'s own `timestamp` is 88 ms earlier.
    private static let stamp = "2026-08-20T00:02:22.509Z"

    /// `last` is the request the counter reports, as Codex writes it beside the cumulative total. It decides what a
    /// child's first own counter means: equal to the total, the child started from zero; less, the counter was seeded.
    private func tokenCount(input: Int, cached: Int, output: Int, last: (input: Int, cached: Int, output: Int) = (1000, 0, 0),
                            at stamp: String = stamp) -> String {
        "{\"timestamp\":\"\(stamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":\(input),\"cached_input_tokens\":\(cached),\"output_tokens\":\(output),\"reasoning_output_tokens\":0,\"total_tokens\":\(input + output)},\"last_token_usage\":{\"input_tokens\":\(last.input),\"cached_input_tokens\":\(last.cached),\"output_tokens\":\(last.output),\"reasoning_output_tokens\":0,\"total_tokens\":\(last.input + last.output)},\"model_context_window\":400000},\"rate_limits\":null}}"
    }

    private func meta(parent: String?, at stamp: String = stamp) -> String {
        let link = parent.map { ",\"parent_thread_id\":\"\($0)\",\"forked_from_id\":\"\($0)\"" } ?? ""
        return "{\"timestamp\":\"\(stamp)\",\"type\":\"session_meta\",\"payload\":{\"id\":\"child\"\(link),\"cwd\":\"/tmp/p\",\"timestamp\":\"2026-08-20T00:02:22.421Z\",\"thread_source\":\"subagent\"}}"
    }

    /// The records that open the child's own turn, in the order the real files write them.
    private func childTurnOpens(at stamp: String = stamp) -> [String] {
        ["{\"timestamp\":\"\(stamp)\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":\"You are an agent in a team.\"}]}}",
         "{\"timestamp\":\"\(stamp)\",\"type\":\"turn_context\",\"payload\":{\"turn_id\":\"child-turn\",\"cwd\":\"/tmp/p\",\"model\":\"gpt-5.6-sol\"}}",
         "{\"timestamp\":\"\(stamp)\",\"type\":\"inter_agent_communication_metadata\",\"payload\":{\"trigger_turn\":true}}",
         "{\"timestamp\":\"\(stamp)\",\"type\":\"response_item\",\"payload\":{\"type\":\"agent_message\",\"author\":\"/root\",\"recipient\":\"/root/worker\",\"content\":[{\"type\":\"input_text\",\"text\":\"Take the freshness check.\"}]}}"]
    }

    /// `aged` sends the rollout down the tail-only path all 330 real threads took (older than 14 days).
    private func record(_ lines: [String], tokensUsed: Int, aged: Bool) throws -> SessionRecord {
        let dir = TestSandbox.tempDirectory("codex-one-stamp")
        let f = dir.appending(path: "rollout-2026-08-19T20-02-22-child.jsonl")
        try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let when = aged ? Date().addingTimeInterval(-25 * 86_400) : Date()
        let thread = CodexSessions.Thread(id: "child", rolloutPath: f.path, createdAt: when, updatedAt: when, cwd: "/tmp/p",
                                          title: "t", tokensUsed: tokensUsed, model: "gpt-5.6-sol", gitBranch: nil,
                                          cliVersion: "0.150.0", firstUserMessage: "", archived: false, isSubagent: true,
                                          source: "subagent")
        return try #require(CodexSessions.record(for: thread))
    }

    @Test(arguments: [false, true])
    func aReplayedPrefixEndsWhereTheChildsOwnTurnBegins(aged: Bool) throws {
        let lines = [meta(parent: "parent"),
                     tokenCount(input: 192_582_096, cached: 188_843_904, output: 471_798),
                     tokenCount(input: 207_900_000, cached: 204_000_000, output: 505_000)]   // the parent at spawn
            + childTurnOpens()
            + [tokenCount(input: 208_451_970, cached: 204_500_000, output: 505_498),
               tokenCount(input: 218_449_048, cached: 214_263_680, output: 538_896)]
        let r = try record(lines, tokensUsed: 218_449_048 + 538_896, aged: aged)
        #expect(r.usage.input == (218_449_048 - 207_900_000) - (214_263_680 - 204_000_000))
        #expect(r.usage.cacheRead == 214_263_680 - 204_000_000)
        #expect(r.usage.output == 538_896 - 505_000)
        #expect(r.replayedTokens == 207_900_000 + 505_000)
        #expect(r.isChild)
    }

    /// 217 of the 330 replay nothing. Where the first counter is the child's own first request — it equals its
    /// `last_token_usage` — every counter is the child's. Before the fix every token of theirs was classed as replay
    /// and then re-booked from `tokens_used` as uncached input, pricing cached reads at ten times their rate.
    @Test(arguments: [false, true])
    func aChildWithNoReplayKeepsEveryCounterItWrote(aged: Bool) throws {
        let lines = [meta(parent: "parent")] + childTurnOpens()
            + [tokenCount(input: 144_469, cached: 94_976, output: 1_588, last: (144_469, 94_976, 1_588)),
               tokenCount(input: 4_495_859, cached: 4_163_072, output: 14_011, last: (160_000, 150_000, 300))]
        let r = try record(lines, tokensUsed: 4_495_859 + 14_011, aged: aged)
        #expect(r.usage.input == 4_495_859 - 4_163_072)
        #expect(r.usage.cacheRead == 4_163_072)
        #expect(r.usage.output == 14_011)
        #expect(r.replayedTokens == 0)
    }

    /// The rollout the numbers above came from did not start from zero: its first counter is 144,469 against a
    /// `last_token_usage` of 22,333, so 122,136 of it was the counter it was seeded with, spent by another thread and
    /// charged there. 92 of this Mac's 998 spawned threads open this way, carrying 2.76 billion input tokens between
    /// them; with no counter ahead of the child's first turn the baseline stayed at zero and the child was charged all
    /// of it.
    @Test(arguments: [false, true])
    func aChildWhoseCounterWasSeededIsChargedOnlyWhatItAdded(aged: Bool) throws {
        let lines = [meta(parent: "parent")] + childTurnOpens()
            + [tokenCount(input: 144_469, cached: 94_976, output: 1_588, last: (22_333, 17_920, 377)),
               tokenCount(input: 4_495_859, cached: 4_163_072, output: 14_011, last: (160_000, 150_000, 300))]
        let r = try record(lines, tokensUsed: 4_495_859 + 14_011, aged: aged)
        let seededInput = 144_469 - 22_333, seededCached = 94_976 - 17_920, seededOutput = 1_588 - 377
        #expect(r.usage.cacheRead == 4_163_072 - seededCached)
        #expect(r.usage.input == (4_495_859 - seededInput) - (4_163_072 - seededCached))
        #expect(r.usage.output == 14_011 - seededOutput)
        #expect(r.replayedTokens == seededInput + seededOutput)
    }

    /// A rate-limit-only event and a counter that reports no request do not decide it; the first request does.
    @Test func theSeedIsReadFromTheFirstCounterThatReportsARequest() throws {
        let rateLimitOnly = "{\"timestamp\":\"\(Self.stamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":null,\"rate_limits\":{}}}"
        let lines = [meta(parent: "parent")] + childTurnOpens()
            + [rateLimitOnly,
               tokenCount(input: 900_000, cached: 800_000, output: 2_000, last: (0, 0, 0)),
               tokenCount(input: 930_000, cached: 820_000, output: 2_500, last: (30_000, 20_000, 500)),
               tokenCount(input: 1_000_000, cached: 880_000, output: 3_000, last: (70_000, 60_000, 500))]
        let r = try record(lines, tokensUsed: 1_003_000, aged: false)
        #expect(r.usage.input + r.usage.cacheRead == 100_000)
        #expect(r.usage.cacheRead == 80_000)
        #expect(r.usage.output == 1_000)
    }

    /// A counter that was read and nets to zero is a zero. `tokens_used` is the replayed history itself.
    @Test(arguments: [false, true])
    func aChildWhoseCounterNeverMovedPastTheReplayIsChargedNothing(aged: Bool) throws {
        let lines = [meta(parent: "parent"),
                     tokenCount(input: 192_582_096, cached: 188_843_904, output: 471_798),
                     tokenCount(input: 207_900_000, cached: 204_000_000, output: 505_000)]
            + childTurnOpens()
        let r = try record(lines, tokensUsed: 207_900_000 + 505_000, aged: aged)
        #expect(r.usage.total == 0, "\(r.usage)")
        #expect(r.replayedTokens == 207_900_000 + 505_000)
    }

    // What was already right stays right.

    /// The shape the two-second window was calibrated on: the replay stamped at spawn, the child's own
    /// counters stamped when they happened. The marker sits between the two, so the prefix is the same.
    @Test func aReplayWithRealTimestampsIsUnchanged() throws {
        let later = "2026-08-20T00:30:00.000Z"
        let lines = [meta(parent: "parent"),
                     tokenCount(input: 45_000_000, cached: 40_000_000, output: 90_000),
                     tokenCount(input: 45_420_620, cached: 40_400_000, output: 91_000)]
            + childTurnOpens(at: later)
            + [tokenCount(input: 49_191_436, cached: 44_000_000, output: 92_000, at: later)]
        let r = try record(lines, tokensUsed: 49_191_436 + 92_000, aged: false)
        #expect(r.usage.input == (49_191_436 - 45_420_620) - (44_000_000 - 40_400_000))
        #expect(r.usage.output == 1_000)
        #expect(r.replayedTokens == 45_420_620 + 91_000)
    }

    /// `tokens_used` still stands in where the rollout gave no counter to read at all, which is what it was for.
    @Test func aRolloutWithNoCounterStillFallsBackToTheStateDatabase() throws {
        let r = try record([meta(parent: nil)] + childTurnOpens(), tokensUsed: 12_345, aged: false)
        #expect(r.usage.input == 12_345)
    }
}

// MARK: - A bucketed Codex bar names the context it stands for, not the sum of its turns

/// `TimelineReadout.build` sums every part across the requests a bar stands for, so a file read twice in one
/// bucket is one contributor (`SweepEightTimelineReadoutTests`). That is right for a Claude bar, whose parts
/// are what *arrived* between two requests, and wrong wherever a part is a whole context: Codex's one part per
/// turn is the thread's cumulative counter, which `TimelineColumns.build` already refuses to stack. The bar
/// was drawn at the last turn's height while the readout beside it named the sum — "#3–4 · 40.0K sent" over
/// "turn 70.0K" — on every Codex thread long enough to bucket: 45 of this Mac's 586 newest rollouts write
/// more than 300 turn counters, the longest 1,787.
///
/// The same rule a Claude bar follows at a break: the stack restarts at a baseline, so a contributor from
/// before the restart is not in the bar and may not be named as its largest.
@Suite struct SweepTenTimelineReadoutTests {
    private func point(_ index: Int, _ context: Int, _ parts: [RequestPart], baseline: Bool = false) -> RequestPoint {
        RequestPoint(index: index, requestKey: "r\(index)", at: nil, context: context, outputTokens: 0,
                     thinkingTokens: nil, model: nil, effort: nil, parts: parts, unattributed: 0, isBaseline: baseline)
    }

    @Test func aBucketedCodexBarNamesItsLastTurnsContext() throws {
        var t = SessionTimeline(recordID: "codex|t", agent: .codex, contextWindow: 400_000, hasParts: false)
        t.points = [10_000, 20_000, 30_000, 40_000].enumerated().map { i, tokens in
            point(i + 1, tokens, [RequestPart(kind: .baseline, tokens: tokens, label: "turn")], baseline: i == 0)
        }
        let columns = TimelineColumns.build(t, limit: 2)
        #expect(columns.count == 2)
        let readout = TimelineReadout.build(columns[1], previous: columns[0])
        #expect(readout.heading.hasSuffix("40.0K sent"))
        #expect(columns[1].bands.map(\.tokens) == [40_000])
        #expect(readout.largest == "turn 40.0K", "the bar is 40.0K high and the readout named \(readout.largest ?? "nothing")")
        #expect(readout.change == "+20.0K since #2")
    }

    /// A break closes the previous bucket, so the large read before it remains visible as its own bar and
    /// the new baseline's readout names only what its bar draws.
    @Test func aClaudeBarThatRestartsInsideItsBucketNamesOnlyWhatItDraws() throws {
        var t = SessionTimeline(recordID: "claude|s", agent: .claude, contextWindow: 200_000)
        t.points = [
            point(1, 10_000, [RequestPart(kind: .baseline, tokens: 10_000)], baseline: true),
            point(2, 12_000, [RequestPart(kind: .toolResult, tokens: 2_000, label: "Bash")]),
            point(3, 180_000, [RequestPart(kind: .toolResult, tokens: 168_000, label: "Read", path: "/p/huge.md")]),
            point(4, 30_000, [RequestPart(kind: .baseline, tokens: 30_000)], baseline: true),   // compacted
        ]
        let columns = TimelineColumns.build(t, limit: 2)
        #expect(columns.map(\.x) == [2, 3, 4])
        #expect(columns[1].bands.map(\.tokens).reduce(0, +) == 180_000)
        #expect(columns[2].bands.map(\.kind) == [.baseline])
        let readout = TimelineReadout.build(columns[2], previous: columns[1])
        #expect(readout.largest == "session baseline 30.0K", "\(readout.largest ?? "nothing")")
        #expect(readout.largestPath == nil)
    }

    /// Everything `SweepEightTimelineReadoutTests` pins stays pinned: with no restart in the bucket, parts are
    /// still summed across its requests.
    @Test func aClaudeBucketWithoutABreakStillSumsItsRequests() throws {
        var t = SessionTimeline(recordID: "claude|s", agent: .claude, contextWindow: 200_000)
        t.points = [
            point(1, 10_000, [RequestPart(kind: .baseline, tokens: 10_000)], baseline: true),
            point(2, 20_000, [RequestPart(kind: .toolResult, tokens: 10_000, label: "Bash")]),
            point(3, 65_000, [RequestPart(kind: .toolResult, tokens: 45_000, label: "Read", path: "/p/huge.md"),
                              RequestPart(kind: .toolResult, tokens: 60_000, label: "Bash")]),
            point(4, 115_000, [RequestPart(kind: .toolResult, tokens: 50_000, label: "Read", path: "/p/huge.md")]),
        ]
        let columns = TimelineColumns.build(t, limit: 2)
        #expect(TimelineReadout.build(columns[1], previous: columns[0]).largest == "Read huge.md 95.0K")
    }
}

// MARK: - A cache priced with an older table is not adopted by the index pass either

/// `SessionIndexer.loadCache()` refused a cache whose `priceTableVersion` was not the current table's, and
/// `pass(previous:)` — called next, with the empty index that refusal left — decoded the same file with no check,
/// reused every unchanged transcript's cost, and stamped the current version on the result. A price change
/// therefore reached no transcript that had not changed since the last index, and the fresh stamp made that
/// permanent. Round 7's re-price happened only because the same change also renamed the cache file; the next
/// table bump (the `gpt-5.6-sol` promotional row says it is due by 2026-11-21) would not have had that help.
@Suite(.sandboxedWrites)
struct SweepTenPriceTableCacheTests {
    private func index(priced version: Int, sentinel: String) -> SessionIndex {
        var idx = SessionIndex()
        // Database-backed, so the prune keeps it without a file to find: the only way it reaches the result
        // of a pass is by being adopted from the cache.
        idx.sessions = [SessionRecord(agent: .opencode, sessionId: sentinel, projectPath: "/tmp/p", title: "stale",
                                      firstPrompt: "", startedAt: Date(), endedAt: Date(), models: ["gpt-5"],
                                      usage: TokenUsage(input: 1_000), costEstimate: 123.45, turns: 1, userMessages: 1,
                                      toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:],
                                      commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                                      contextWindow: nil, transcriptPath: "db:opencode:\(sentinel)", transcriptBytes: 0,
                                      cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)]
        idx.indexedAt = Date()
        idx.priceTableVersion = version
        return idx
    }

    @Test func bothReadersApplyTheSameRule() throws {
        let stale = try #require(SessionIndexer.encodeCache(index(priced: Pricing.tableVersion - 1, sentinel: "a")))
        let current = try #require(SessionIndexer.encodeCache(index(priced: Pricing.tableVersion, sentinel: "b")))
        #expect(SessionIndexer.adoptableCache(stale) == nil)
        #expect(SessionIndexer.adoptableCache(current)?.sessions.map(\.sessionId) == ["b"])
        #expect(SessionIndexer.adoptableCache(nil) == nil)
    }

    /// The app's own sequence: `loadCache()` at bootstrap, then the first scan's `pass` with what that left.
    @Test func aStalePricedCacheIsNotReusedByTheFirstPass() async throws {
        let dir = TestSandbox.tempDirectory("stale-price-cache")
        let sentinel = "herdway-sweep-ten-\(UUID().uuidString)"
        let stale = try #require(SessionIndexer.encodeCache(index(priced: Pricing.tableVersion - 1, sentinel: sentinel)))
        try stale.write(to: dir.appending(path: SessionIndexer.cacheFileName))

        let indexer = TestSandbox.sessionIndexer(cacheDirectory: dir)
        #expect(await indexer.loadCache() == nil)
        let pass = await indexer.pass(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        #expect(!pass.index.sessions.contains { $0.sessionId == sentinel },
                "the pass re-used a record priced with table \(Pricing.tableVersion - 1)")
        #expect(pass.index.priceTableVersion == Pricing.tableVersion)
    }
}

// MARK: - The project list has one order

/// `ProjectAssembler.assemble` sorted by `lastUsed` alone over a dictionary's values. About 97 of this Mac's
/// projects are known only from an agent's config and carry no date, so they tied, and a tie came out in the
/// order Swift's per-process hash seed gave the dictionary: a different Projects list on every launch.
@Suite(.sandboxedWrites)
struct SweepTenProjectOrderTests {
    @Test func undatedProjectsComeOutInPathOrderWhateverOrderTheyArriveIn() {
        let paths = (0..<12).map { "/herdway-sweep-ten/project-\(String(format: "%02d", $0))" }
        func skill(_ path: String) -> SkillRecord {
            SkillRecord(agent: .claude, scope: .project, visibleTo: [.claude], projectPath: path, pluginId: nil, name: "s",
                        directoryName: "s", description: "", whenToUse: nil, path: path + "/.claude/skills/s",
                        skillFilePath: path + "/.claude/skills/s/SKILL.md", directoryBytes: 0, fileCount: 1, skillFileBytes: 0,
                        bodyTokensEstimate: 0, descriptionTokensEstimate: 0, frontmatter: [:], disableModelInvocation: false,
                        userInvocable: true, allowedTools: [], model: nil, contextMode: nil, paths: [], scriptFiles: [],
                        binaryFiles: [], isSymlink: false, symlinkTarget: nil, isGitRepo: false, gitRemote: nil,
                        hasHashManifest: false, contentHash: "", modified: nil, usageCount: 0, lastUsed: nil,
                        enabledState: .enabled, issues: [], security: SecuritySummary(), frontmatterError: nil)
        }
        for order in [paths, paths.reversed(), paths.shuffled()] {
            var inv = Inventory()
            inv.skills = order.map(skill)
            let listed = ProjectAssembler.assemble(inventory: inv, sessions: SessionIndex(), includeTemporary: true)
                .map(\.path).filter { $0.hasPrefix("/herdway-sweep-ten/") }
            #expect(listed == paths)
        }
    }
}

// MARK: - The Doctor does not offer to trash live data

/// `DiskAudit` filed two folders as reclaimable, and every reclaimable entry over 100 MB becomes a Doctor card
/// with a "Move to Trash" button and the sentence "Safe to trash when <agent> is not running":
///
/// * `~/.codex/sqlite`, labelled "older database generations". On this Mac it holds `codex-dev.db`, which the
///   ChatGPT app had open while this was written — its automations, inbox items and thread catalog — beside the
///   June copies of `logs_2` and `state_5` the label described.
/// * `~/.cursor/worktrees`, labelled "cache or log data". Each folder in it is a git worktree Cursor made for a
///   background agent, registered in its repository's `.git/worktrees` (four here, 1.7 GB), which may hold
///   uncommitted work. Trashed, the work goes with it and the repository keeps a record pointing at nothing.
@Suite(.sandboxedWrites)
struct SweepTenDiskReclaimTests {
    private func entry(_ agent: AgentKind, _ path: String) throws -> DiskEntry {
        let name = URL(fileURLWithPath: path).lastPathComponent
        let k = try #require(DiskAudit.classification(agent: agent, name: name), "\(name) is not in the table")
        return DiskEntry(agent: agent, path: path, bytes: 1_800_000_000, files: 900, truncated: false,
                         category: k.category, reclaimable: k.reclaimable, note: k.note)
    }

    @Test func liveDatabasesAndWorktreesAreNotReclaimable() throws {
        #expect(try !entry(.codex, "/h/.codex/sqlite").reclaimable)
        #expect(try !entry(.cursor, "/h/.cursor/worktrees").reclaimable)
    }

    @Test(arguments: ["globalStorage", "workspaceStorage"])
    func cursorDesktopHistoryIsNotOfferedForCleanup(_ folder: String) async throws {
        let history = try entry(.cursor, "/h/Library/Application Support/Cursor/User/\(folder)")
        #expect(history.category == "Transcripts")
        #expect(!history.reclaimable)
        var disk = DiskReport()
        disk.entries = [history]
        disk.freeBytes = 200_000_000_000
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: [:],
                                                     bench: [:], disk: disk, environment: [:])
        #expect(!findings.contains { finding in
            finding.paths.contains(history.path) && finding.fixes.contains { if case .trash = $0.kind { true } else { false } }
        })
        #expect(disk.reclaimableBytes == 0)
    }

    @Test func theDoctorOffersNoTrashForThem() async throws {
        var disk = DiskReport()
        disk.freeBytes = 200_000_000_000
        disk.entries = [try entry(.codex, "/h/.codex/sqlite"), try entry(.cursor, "/h/.cursor/worktrees"),
                        try entry(.claude, "/h/.claude/debug")]
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: [:],
                                                     bench: [:], disk: disk, environment: [:])
        let trashed = findings.filter { $0.fixes.contains { if case .trash = $0.kind { true } else { false } } }.flatMap(\.paths)
        #expect(!trashed.contains("/h/.codex/sqlite"))
        #expect(!trashed.contains("/h/.cursor/worktrees"))
        // What is genuinely a cache still gets its button.
        #expect(trashed.contains("/h/.claude/debug"))
        #expect(disk.reclaimableBytes == 1_800_000_000)
    }
}

// MARK: - Where Claude Code keeps an MCP server's on/off switch

/// Herdway had the two Claude Code MCP switches in each other's files (see `ClaudeProjectMCPSwitches`; both read
/// out of Claude Code 2.1.272's bundled source, whose own help text says the same thing):
///
/// * `/mcp disable` writes `disabledMcpServers` into the **project's entry in `~/.claude.json`**, and Claude Code
///   filters every scope's servers through it. Herdway read the key from settings files — so a server disabled
///   the way Claude Code disables one was listed as running, and one "disabled" by a settings key Claude Code
///   never reads was listed as stopped — and its Disable button wrote it there and reported success.
/// * A `.mcp.json` server's approval is decided from the **settings** sources: the approval dialog writes
///   `enabledMcpjsonServers` into `.claude/settings.local.json`, and a migration moves the old `~/.claude.json`
///   fields there. Herdway read only the old fields, so every server approved by a current build stayed "awaiting
///   approval": never benched, out of the startup forecast, and no finding for a command that is missing.
@Suite(.sandboxedWrites)
struct SweepTenClaudeMCPSwitchTests {
    /// The migrated shape of a project entry: the legacy lists are still there, and empty.
    private let migratedEntry: [String: Any] = ["enabledMcpjsonServers": [String](), "disabledMcpjsonServers": [String]()]

    private func mcpJson(_ names: [String]) -> (path: String, servers: [String: [String: Any]]) {
        ("/p/.mcp.json", Dictionary(uniqueKeysWithValues: names.map { ($0, ["command": "/bin/echo"] as [String: Any]) }))
    }

    private func servers(entry: [String: Any], settings: [[String: Any]], mcp: [String] = []) -> [String: MCPServerRecord] {
        let records = MCPScanner.claudeProjectServers(project: "/p", entry: entry, stateFile: "/h/.claude.json", settings: settings,
                                                      mcpJson: mcp.isEmpty ? nil : mcpJson(mcp))
        return Dictionary(uniqueKeysWithValues: records.map { ($0.name, $0) })
    }

    @Test func aServerApprovedInLocalSettingsIsApproved() {
        let s = servers(entry: migratedEntry, settings: [["enabledMcpjsonServers": ["docs"]]], mcp: ["docs", "repl"])
        #expect(s["docs"]?.enabled == true, "\(s["docs"]?.enabledReason ?? "")")
        #expect(s["repl"]?.awaitsProjectApproval == true)
    }

    @Test func aServerRejectedInSettingsIsRejectedEvenWhenAllAreApproved() {
        let s = servers(entry: migratedEntry, settings: [["enableAllProjectMcpServers": true], ["disabledMcpjsonServers": ["repl"]]],
                        mcp: ["docs", "repl"])
        #expect(s["docs"]?.enabled == true)
        #expect(s["repl"]?.enabled == false)
        #expect(s["repl"]?.enabledReason == ClaudeProjectMCPSwitches.rejectedReason)
        #expect(s["repl"]?.awaitsProjectApproval == false)
    }

    /// A project whose entry was never migrated still reads as it did.
    @Test func theLegacyEntryFieldsStillCount() {
        let s = servers(entry: ["enabledMcpjsonServers": ["docs"], "disabledMcpjsonServers": ["repl"]], settings: [], mcp: ["docs", "repl", "new"])
        #expect(s["docs"]?.enabled == true)
        #expect(s["repl"]?.enabledReason == ClaudeProjectMCPSwitches.rejectedReason)
        #expect(s["new"]?.awaitsProjectApproval == true)
    }

    /// Names compare as Claude Code compares them: anything outside [A-Za-z0-9_-] as an underscore.
    @Test func namesCompareTheWayClaudeCodeComparesThem() {
        let s = servers(entry: migratedEntry, settings: [["enabledMcpjsonServers": ["my_server"]]], mcp: ["my.server"])
        #expect(s["my.server"]?.enabled == true)
    }

    /// `/mcp disable`, recorded in the project's entry, stops a local-scope server and a `.mcp.json` one alike.
    @Test func mcpDisableInTheProjectEntryStopsServersOfEveryProjectScope() {
        var entry = migratedEntry
        entry["disabledMcpServers"] = ["local-a", "docs"]
        entry["mcpServers"] = ["local-a": ["command": "/bin/echo"], "local-b": ["command": "/bin/echo"]]
        let s = servers(entry: entry, settings: [["enableAllProjectMcpServers": true]], mcp: ["docs"])
        #expect(s["local-a"]?.enabled == false)
        #expect(s["local-a"]?.enabledReason == ClaudeProjectMCPSwitches.disabledReason)
        #expect(s["local-b"]?.enabled == true)
        #expect(s["docs"]?.enabledReason == ClaudeProjectMCPSwitches.disabledReason)
    }

    /// The key in a settings file is one Claude Code never reads.
    @Test func disabledMcpServersInASettingsFileStopsNothing() {
        var entry = migratedEntry
        entry["mcpServers"] = ["local-a": ["command": "/bin/echo"]]
        let s = servers(entry: entry, settings: [["disabledMcpServers": ["local-a"]]])
        #expect(s["local-a"]?.enabled == true)
    }

    /// Herdway never writes `~/.claude.json`, so for a user- or local-scope server the Doctor offers the command
    /// that works instead of a settings write that does not. A `.mcp.json` server keeps its real switch.
    @Test func theDoctorOffersNoInertDisableWrite() async throws {
        func server(_ name: String, scope: ConfigScope, project: String?, source: String) -> MCPServerRecord {
            MCPServerRecord(agent: .claude, scope: scope, projectPath: project, pluginId: nil, name: name, transport: .stdio,
                            command: "definitely-not-a-command-\(name)", args: [], envKeys: [], unresolvedEnvVars: [], url: nil,
                            headerKeys: [], enabled: true, enabledReason: nil, sourceFile: source, startupTimeoutSec: nil,
                            toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: nil, commandFound: false,
                            usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
        }
        var inv = Inventory()
        inv.mcpServers = [server("user-srv", scope: .user, project: nil, source: "/h/.claude.json"),
                          server("local-srv", scope: .project, project: "/p", source: "/h/.claude.json"),
                          server("json-srv", scope: .project, project: "/p", source: "/p/.mcp.json")]
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:],
                                                     disk: DiskReport(), environment: [:])
        func fixes(_ name: String) -> [FixKind] { findings.filter { $0.id.hasPrefix("mcp.notfound.") && $0.title.contains(name) }.flatMap(\.fixes).map(\.kind) }
        for name in ["user-srv", "local-srv"] {
            #expect(!fixes(name).contains { if case .claudeMCPDisabled = $0 { true } else { false } }, "\(name): \(fixes(name))")
            #expect(fixes(name).contains(.copyCommand(command: "/mcp disable \(name)")), "\(name): \(fixes(name))")
        }
        #expect(fixes("json-srv").contains(.claudeMCPDisabled(settingsFile: "/p/.claude/settings.local.json", key: "disabledMcpjsonServers", name: "json-srv", disabled: true)))
    }
}

// MARK: - MCP start-up timeouts, as the agents apply them now

/// Two defaults Herdway measured cold starts against were not the agents' own:
///
/// * **Codex's default is 30 s**, not 10: openai/codex#16080 (2026-03-28, "Increase MCP startup timeout")
///   changed `DEFAULT_STARTUP_TIMEOUT`, months before the 0.148.0 Herdway's readers were verified on. Every stdio
///   server starting in 10–30 s drew a high-severity "exceeds Codex's own 10 s default, so Codex gives up"
///   and an offer to write a `startup_timeout_sec` no larger than the default already in force. Codex also
///   accepts `startup_timeout_ms` (the seconds key wins), which Herdway never read.
/// * **Claude Code reads no per-server key.** Its limit is `MCP_TIMEOUT` (ms) or 30 s for every server
///   (`Oc()` in 2.1.272); a `startup_timeout_sec` in a `.mcp.json` is inert, yet Herdway let it replace the
///   limit — a 45 s start under a value of 60 read "within the 60 s limit" while Claude Code gave up at 30.
@Suite(.sandboxedWrites)
struct SweepTenMCPTimeoutTests {
    private func record(_ agent: AgentKind, fields: MCPFields, source: String) -> MCPServerRecord {
        MCPScanner.record(name: "srv", fields: fields, agent: agent, scope: .user, projectPath: nil, pluginId: nil,
                          sourceFile: source, enabled: true, enabledReason: nil)
    }

    private func findings(_ s: MCPServerRecord, ms: Double) async -> [DoctorFinding] {
        var inv = Inventory()
        inv.mcpServers = [s]
        let bench = [s.id: MCPBenchResult(serverId: s.id, date: Date(), ok: true, error: nil, initializeMs: ms, toolsListMs: 5,
                                          totalMs: ms + 5, toolCount: 3, resourceCount: 0, promptCount: 0, schemaBytes: 100,
                                          schemaTokensEstimate: 30, serverName: s.name, serverVersion: nil, protocolVersion: nil,
                                          tools: [], stderrTail: "", resolvedCommand: "/bin/echo")]
        return await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: bench,
                                             disk: DiskReport(), environment: [:])
    }

    @Test func aCodexServerStartingInTwentySecondsIsWithinCodexsDefault() async throws {
        let s = record(.codex, fields: MCPFields(toml: ["command": .string("/bin/echo")]), source: "/h/.codex/config.toml")
        let out = await findings(s, ms: 20_000)
        #expect(!out.contains { $0.id == "mcp.bench.slow.\(s.id)" }, "Codex 0.148 waits 30 s for it")
        let slowish = try #require(out.first { $0.id == "mcp.bench.slowish.\(s.id)" })
        #expect(slowish.detail.contains("It is within Codex's own 30 s default start-up timeout."))
    }

    @Test func codexAcceptsMillisecondsAndTheSecondsKeyWins() {
        let ms = MCPFields(toml: ["command": .string("x"), "startup_timeout_ms": .int(2500)])
        #expect(ms.startupTimeout == 2.5)
        let both = MCPFields(toml: ["command": .string("x"), "startup_timeout_ms": .int(2500), "startup_timeout_sec": .int(90)])
        #expect(both.startupTimeout == 90)
        #expect(MCPFields(json: ["command": "x", "startup_timeout_ms": 4000]).startupTimeout == 4)
    }

    @Test func aClaudeServersOwnStartupTimeoutIsNotTheLimit() async throws {
        let s = record(.claude, fields: MCPFields(json: ["command": "/bin/echo", "startup_timeout_sec": 60]), source: "/p/.mcp.json")
        let timeout = MCPStartupTimeout(server: s)
        #expect(timeout.seconds == 30)
        #expect(timeout.key == "MCP_TIMEOUT")
        let f = try #require(await findings(s, ms: 45_000).first { $0.id == "mcp.bench.slow.\(s.id)" })
        #expect(f.detail.contains("This separate bench exceeded Claude Code's own 30 s default"))
        #expect(!s.issues.contains { $0.hasPrefix("startup_timeout_sec") })
    }

    /// The tool-call sentence quoted Codex's old 60 s (it is 120 s since openai/codex#12405) and Claude Code's
    /// start-up variable, which is not the one that bounds a tool call.
    @Test func theToolTimeoutSentenceNamesTheSwitchesThatBoundAToolCall() async throws {
        var s = record(.codex, fields: MCPFields(toml: ["command": .string("/bin/echo")]), source: "/h/.codex/config.toml")
        s.usageCount = 10; s.errorCount = 5; s.timeoutCount = 5
        var inv = Inventory()
        inv.mcpServers = [s]
        let out = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:],
                                                disk: DiskReport(), environment: [:])
        let f = try #require(out.first { $0.id == "mcp.errors.\(s.id)" })
        #expect(f.detail.contains("tool_timeout_sec is 120 s by default"))
        #expect(f.detail.contains("MCP_TOOL_TIMEOUT"))
    }
}

// MARK: - A Codex thread whose counter started again

/// `CodexSessions.indexed` charged a thread its last `total_token_usage`. That counter is cumulative only until
/// Codex starts it again — after an interrupted turn, a fresh `task_started` in a new process writes a counter
/// equal to its own `last_token_usage` — so every segment before the last was dropped. 20 of this Mac's threads
/// restarted; one was charged 117,083,964 tokens of the 150,888,897 its counters add up to. Codex's own
/// `tokens_used` keeps only the last segment as well (it equals the final counter on all 20), so it could not
/// have caught this. Of the 29 falls in the whole store, 28 are restarts from the turn's own usage and one is a
/// restart to zero; none is a partial rewind.
@Suite(.sandboxedWrites)
struct SweepTenCodexCounterRestartTests {
    private func tokenCount(_ stamp: String, input: Int, cached: Int = 0, output: Int, last: Int? = nil) -> String {
        let total = input + output
        return "{\"timestamp\":\"\(stamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":\(input),\"cached_input_tokens\":\(cached),\"output_tokens\":\(output),\"reasoning_output_tokens\":0,\"total_tokens\":\(total)},\"last_token_usage\":{\"input_tokens\":\(last ?? input),\"total_tokens\":\(last ?? total)},\"model_context_window\":400000},\"rate_limits\":null}}"
    }

    private func record(_ lines: [String], parent: String? = nil) throws -> SessionRecord {
        let dir = TestSandbox.tempDirectory("codex-restart")
        let f = dir.appending(path: "rollout-2026-09-11T12-00-00-thread.jsonl")
        let link = parent.map { ",\"parent_thread_id\":\"\($0)\"" } ?? ""
        let meta = "{\"timestamp\":\"2026-09-11T16:00:00.000Z\",\"type\":\"session_meta\",\"payload\":{\"id\":\"thread\"\(link),\"cwd\":\"/tmp/p\",\"timestamp\":\"2026-09-11T16:00:00.000Z\"}}"
        try ([meta] + lines).joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let thread = CodexSessions.Thread(id: "thread", rolloutPath: f.path, createdAt: Date(), updatedAt: Date(), cwd: "/tmp/p",
                                          title: "t", tokensUsed: 0, model: "gpt-6-astra", gitBranch: nil, cliVersion: "0.154.0",
                                          firstUserMessage: "", archived: false, isSubagent: parent != nil, source: "cli")
        return try #require(CodexSessions.record(for: thread))
    }

    /// The shape on this Mac: a long turn interrupted at 33.8M, a new process two minutes later counting again.
    @Test func everySegmentIsCharged() throws {
        let r = try record([
            tokenCount("2026-09-11T16:10:00.000Z", input: 20_000_000, cached: 19_000_000, output: 60_000),
            tokenCount("2026-09-11T16:15:46.635Z", input: 33_700_000, cached: 33_000_000, output: 104_933),
            #"{"timestamp":"2026-09-11T16:16:37.507Z","type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}"#,
            #"{"timestamp":"2026-09-11T16:18:03.517Z","type":"event_msg","payload":{"type":"task_started"}}"#,
            tokenCount("2026-09-11T16:18:42.383Z", input: 222_057, output: 926),
            tokenCount("2026-09-11T17:00:00.000Z", input: 1_000_000, cached: 800_000, output: 5_000, last: 50_000),
        ])
        #expect(r.usage.output == 104_933 + 5_000)
        #expect(r.usage.cacheRead == 33_000_000 + 800_000)
        #expect(r.usage.input == (33_700_000 - 33_000_000) + (1_000_000 - 800_000))
        #expect(r.transcriptFullyParsed)
    }

    /// A monotonic counter, the ordinary case, is unchanged.
    @Test func aCounterThatNeverFellIsItsLastValue() throws {
        let r = try record([
            tokenCount("2026-09-11T16:10:00.000Z", input: 1_000_000, output: 5_000),
            tokenCount("2026-09-11T16:20:00.000Z", input: 3_000_000, output: 9_000, last: 2_000_000),
        ])
        #expect(r.usage.input == 3_000_000)
        #expect(r.usage.output == 9_000)
    }

    /// The replayed prefix is the parent's history, restarts and all: none of it is the child's, and a fall
    /// inside it is the parent's restart, not the child's.
    @Test func aRestartInsideAReplayedPrefixIsTheParentsNotTheChilds() throws {
        let r = try record([
            tokenCount("2026-09-11T16:00:00.100Z", input: 50_000_000, output: 100_000),
            tokenCount("2026-09-11T16:00:00.100Z", input: 1_000, output: 10),            // the parent restarted
            tokenCount("2026-09-11T16:00:00.100Z", input: 2_000_000, output: 20_000),     // the parent at spawn
            tokenCount("2026-09-11T16:30:00.000Z", input: 2_500_000, output: 25_000, last: 500_000),
            tokenCount("2026-09-11T16:40:00.000Z", input: 3_000_000, output: 30_000, last: 500_000),
        ], parent: "parent")
        #expect(r.usage.input == 1_000_000)
        #expect(r.usage.output == 10_000)
        #expect(r.replayedTokens == 2_020_000)
    }

    /// A child whose own counter started again at once is charged its own segment, not zero.
    @Test func aRestartRightAfterTheReplayIsStillOne() throws {
        let r = try record([
            tokenCount("2026-09-11T16:00:00.100Z", input: 2_000_000, output: 20_000),
            tokenCount("2026-09-11T16:30:00.000Z", input: 100_000, output: 1_000),
            tokenCount("2026-09-11T16:40:00.000Z", input: 500_000, output: 4_000, last: 400_000),
        ], parent: "parent")
        #expect(r.usage.input == 500_000)
        #expect(r.usage.output == 4_000)
    }
}

// MARK: - The Claude skill listing budget, per model

/// Claude Code sizes the skill listing as `floor(window × chars per token × skillListingBudgetFraction)`, and both
/// factors depend on the model (`mp`/`Wf` in 2.1.272's bundled source): three characters per token for every model
/// outside a list of older ones, which keep four, and a 1M window for a model its table marks `native_1m`, whether
/// or not the name says `[1m]`. Herdway used four for every model and 1M only for a name containing `1m`. This Mac
/// runs `opus[1m]` — `claude-opus-5` — and Herdway said 40,000 characters where Claude Code budgets 30,000, so a
/// listing between the two read as fitting while Claude Code was shortening it; a machine with no `model` setting
/// running Opus 5 was told 8,000 and handed a high-severity "descriptions are silently dropped".
@Suite(.sandboxedWrites)
struct SweepTenClaudeListingBudgetTests {
    private func config(_ dir: URL, settings: [String: Any]) -> ClaudeConfig {
        ClaudeConfig(home: dir, userSettingsPath: dir.appending(path: "settings.json").path, userSettings: settings)
    }

    private func budget(_ claude: ClaudeConfig, dir: URL, model: String? = nil, window: Int = 200_000) -> Int {
        var cache = ContextForecaster.FileTokenCache()
        return ContextForecaster.projectItems(agent: .claude, project: "/fixture/p", inv: Inventory(), bench: [:], claude: claude,
                                              codex: CodexConfig(home: dir, configPath: dir.appending(path: "config.toml").path, text: ""),
                                              claudeWindow: window, claudeModel: model, cache: &cache).budgetChars
    }

    @Test func claudeCodesOwnRatiosAndWindows() {
        #expect(ClaudeModelBudget.charsPerToken(model: "opus[1m]") == 3)
        #expect(ClaudeModelBudget.charsPerToken(model: "claude-opus-5") == 3)
        #expect(ClaudeModelBudget.charsPerToken(model: "claude-fable-5-1") == 3)
        #expect(ClaudeModelBudget.charsPerToken(model: "claude-opus-4-6") == 4)
        #expect(ClaudeModelBudget.charsPerToken(model: "claude-sonnet-4-5-20250929") == 4)
        #expect(ClaudeModelBudget.charsPerToken(model: "claude-opus-4-20250514") == 4)
        #expect(ClaudeModelBudget.charsPerToken(model: "sonnet") == 3)            // Sonnet 5.5 in 2.1.284; Sonnet 4.6 (4) in 2.1.280 and before
        #expect(ClaudeModelBudget.charsPerToken(model: "claude-sonnet-4-6") == 4)
        #expect(ClaudeModelBudget.charsPerToken(model: nil) == 4)

        #expect(ClaudeModelBudget.window(model: "claude-opus-5", fallback: 200_000) == 1_000_000)
        #expect(ClaudeModelBudget.window(model: "claude-sonnet-4-6", fallback: 200_000) == 200_000)
        #expect(ClaudeModelBudget.window(model: "sonnet", fallback: 200_000) == 1_000_000)   // the alias now names a native-1M model
        #expect(ClaudeModelBudget.window(model: "claude-sonnet-5-5", fallback: 200_000) == 1_000_000)
        #expect(ClaudeModelBudget.window(model: "sonnet[1m]", fallback: 200_000) == 1_000_000)
        #expect(ClaudeModelBudget.window(model: nil, fallback: 500_000) == 500_000)
    }

    /// This Mac's own setting.
    @Test func opusOneMillionIsThirtyThousandCharacters() {
        let dir = TestSandbox.tempDirectory("listing-budget-opus")
        #expect(budget(config(dir, settings: ["model": "opus[1m]"]), dir: dir) == 30_000)
    }

    /// No `model` in settings: the model the most recent session ran on decides, not the 200K preference.
    @Test func withNoSettingTheLastSessionsModelDecides() {
        let dir = TestSandbox.tempDirectory("listing-budget-session")
        let claude = config(dir, settings: [:])
        func session(_ id: String, model: String, ended: TimeInterval, child: Bool = false) -> SessionRecord {
            var r = SessionRecord(agent: .claude, sessionId: id, projectPath: "/fixture/p", title: id, firstPrompt: "",
                                  startedAt: Date(timeIntervalSince1970: ended - 60), endedAt: Date(timeIntervalSince1970: ended),
                                  models: [model], usage: TokenUsage(), costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:],
                                  toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                                  firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id)",
                                  transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: child, source: nil, resumeCommand: nil)
            if child { r.parentSessionId = "old" }
            return r
        }
        var idx = SessionIndex()
        idx.sessions = [session("old", model: "claude-sonnet-4-6", ended: 1_000),
                        session("new", model: "claude-opus-5", ended: 2_000),
                        session("new:agent-1", model: "claude-haiku-4-5", ended: 3_000, child: true)]
        let model = ContextForecaster.claudeListingModel(claude: claude, sessions: idx)
        #expect(model == "claude-opus-5")
        #expect(budget(claude, dir: dir, model: model) == 30_000)
    }

    /// What was already right stays right: an older model, no `[1m]`, the preference's window, four per token.
    @Test func anOlderModelKeepsFourCharactersAndThePreferencesWindow() {
        let dir = TestSandbox.tempDirectory("listing-budget-legacy")
        #expect(budget(config(dir, settings: ["model": "claude-sonnet-4-5"]), dir: dir) == 8_000)
        #expect(budget(config(dir, settings: [:]), dir: dir) == 8_000)
    }
}

// MARK: - A skill's override is keyed by its folder, and `-off` is a name

/// Two readings of a skill's folder that were not Claude Code's:
///
/// * **`skillOverrides` is keyed by the folder name.** Claude Code 2.1.272 names a skill it loads from a
///   directory after that directory (`skillName`) and keeps a front-matter `name` only for display; the override
///   lookup (`PUe`) and the listing entry both use the folder name. Herdway keyed both on the front-matter name, so
///   for a skill whose names differ an override Claude Code honours read as absent — and the Skills toggle wrote a
///   key Claude Code never looks up, after a preview and a backup, and reported success.
/// * **A folder ending in `-off` is an ordinary name.** `sign-off` and `hands-off` were listed as "Disabled ·
///   folder renamed" while every agent loads them.
@Suite(.sandboxedWrites)
struct SweepTenSkillFolderTests {
    private func skill(folder: String, frontMatterName: String?, overrides: [String: String] = [:]) throws -> SkillRecord {
        let root = TestSandbox.tempDirectory("skill-folder")
        let dir = root.appending(path: "skills/\(folder)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let nameLine = frontMatterName.map { "name: \($0)\n" } ?? ""
        let file = dir.appending(path: "SKILL.md")
        try "---\n\(nameLine)description: Does a thing when asked.\n---\n\nBody.\n".write(to: file, atomically: true, encoding: .utf8)
        let claude = ClaudeConfig(home: root, userSettingsPath: root.appending(path: "settings.json").path,
                                  userSettings: overrides.isEmpty ? [:] : ["skillOverrides": overrides])
        let codex = CodexConfig(home: root, configPath: root.appending(path: "config.toml").path, text: "")
        let location = SkillLocation(url: root.appending(path: "skills"), scope: .user, owner: .claude, visibleTo: [.claude],
                                     projectPath: nil, pluginId: nil, disabledReason: nil)
        return try #require(SkillScanner.parse(dir: dir, skillFile: file, location: location, claude: claude, codex: codex, lock: [:]))
    }

    @Test func anOverrideUnderTheFolderNameHoldsTheSkill() throws {
        let s = try skill(folder: "dir-a", frontMatterName: "pretty-a", overrides: ["dir-a": "off"])
        #expect(!s.enabledState.isEnabled, "\(s.enabledState)")
        #expect(s.claudeSwitchAction == .enable)
    }

    @Test func anOverrideUnderTheDisplayNameHoldsNothing() throws {
        let s = try skill(folder: "dir-a", frontMatterName: "pretty-a", overrides: ["pretty-a": "off"])
        #expect(s.enabledState.isEnabled, "\(s.enabledState)")
    }

    /// The key the toggle writes is the key the lookup reads.
    @Test func theToggleWritesTheFolderName() throws {
        let s = try skill(folder: "dir-a", frontMatterName: "pretty-a")
        #expect(SkillScanner.claudeOverrideKey(name: s.name, directoryName: s.directoryName, pluginId: s.pluginId) == "dir-a")
        #expect(SkillScanner.claudeOverrideKey(name: "tool", directoryName: "tool-dir", pluginId: "p@m") == "tool")
    }

    @Test func aFolderEndingInOffIsNotASwitch() throws {
        #expect(try skill(folder: "sign-off", frontMatterName: "sign-off").enabledState.isEnabled)
        #expect(try !skill(folder: "old-skill.disabled", frontMatterName: nil).enabledState.isEnabled)
    }

    /// A skill whose two names agree reads exactly as before.
    @Test func matchingNamesAreUnchanged() throws {
        let s = try skill(folder: "same", frontMatterName: "same", overrides: ["same": "name-only"])
        #expect(s.enabledState == .restricted(reason: "skillOverrides: name-only"))
    }
}

// MARK: - Scanner readings the agents do not share

/// Each of these is a place the scanner read a file differently from the agent that owns it, checked against
/// that agent's own code (Claude Code 2.1.272's bundled source, codex-rs as of May 2026).
@Suite(.sandboxedWrites)
struct SweepTenScannerSemanticsTests {
    private func claude(_ dir: URL, user: [String: Any] = [:], state: [String: Any] = [:]) -> ClaudeConfig {
        ClaudeConfig(home: dir, userSettingsPath: dir.appending(path: "settings.json").path, userSettings: user, state: state)
    }

    // `enabledPlugins` allows a list of version constraints per plugin, which is a plugin that is on. The map was
    // cast whole to `[String: Bool]`, so one such entry erased every plugin beside it.
    @Test func aVersionConstrainedPluginDoesNotEraseTheOthers() {
        let switches = ClaudeConfig.pluginSwitches(["p1@m": true, "p2@m": ["^1.0.0"], "p3@m": false])
        #expect(switches == ["p1@m": true, "p2@m": true, "p3@m": false])
        let c = claude(TestSandbox.tempDirectory("plugin-array"), user: ["enabledPlugins": ["p1@m": true, "p2@m": ["^1.0.0"]]])
        #expect(c.enabledPlugins()["p1@m"] == true)
    }

    // The first project in a dictionary's order used to decide a plugin two projects disagree on.
    @Test func projectsThatDisagreeAboutAPluginGiveOneAnswerInAnyOrder() {
        let a = (path: "/p/a", settings: [["enabledPlugins": ["p@m": false]] as [String: Any]])
        let b = (path: "/p/b", settings: [["enabledPlugins": ["p@m": true]] as [String: Any]])
        for order in [[a, b], [b, a]] {
            let e = PluginScanner.claudeEnablement(user: [:], projects: order)
            #expect(e["p@m"]?.0 == true)
            #expect(e["p@m"]?.1 == .project)
        }
        // A project that turns a plugin on beats the user's own `false`, as Claude Code's `enabledPlugins` schema says
        // ("user < project < local"), and the user's `true` is not undone by a project's `false` elsewhere.
        let overridden = PluginScanner.claudeEnablement(user: ["p@m": false], projects: [b])["p@m"]
        #expect(overridden?.0 == true && overridden?.1 == .project)
        #expect(PluginScanner.claudeEnablement(user: ["p@m": false], projects: [a])["p@m"]?.0 == false)
        let kept = PluginScanner.claudeEnablement(user: ["p@m": true], projects: [a])["p@m"]
        #expect(kept?.0 == true && kept?.1 == .user)
    }

    // `disableAllHooks` is read from the merged settings: the nearest file that sets it decides for every hook.
    @Test func disableAllHooksInUserSettingsReachesProjectHooks() throws {
        let dir = TestSandbox.tempDirectory("disable-all-hooks")
        let project = dir.appending(path: "proj")
        try FileManager.default.createDirectory(at: project.appending(path: ".claude"), withIntermediateDirectories: true)
        #expect(claude(dir, user: ["disableAllHooks": true]).disablesAllHooks(project: project.path))
        try #"{"disableAllHooks": false}"#.write(to: project.appending(path: ".claude/settings.local.json"), atomically: true, encoding: .utf8)
        #expect(!claude(dir, user: ["disableAllHooks": true]).disablesAllHooks(project: project.path), "the nearer file wins")
        #expect(!claude(dir).disablesAllHooks(project: nil))
    }

    // A script run by its own path needs the execute bit whatever its shebang says.
    @Test func aNonExecutableScriptWithAShebangGetsItsFinding() async throws {
        let dir = TestSandbox.tempDirectory("hook-shebang")
        let script = dir.appending(path: "check.sh")
        try "#!/bin/bash\necho ok\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: script.path)
        var inv = Inventory()
        inv.hooks = HookScanner.parseClaudeStyle(["PreToolUse": [["matcher": "", "hooks": [["type": "command", "command": script.path]]]]],
                                                 source: .init(file: dir.appending(path: "settings.json").path, agent: .claude, scope: .user, projectPath: nil, pluginId: nil))
        #expect(inv.hooks.first?.interpreter == "bash")
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport(), environment: [:])
        #expect(findings.contains { $0.id.hasPrefix("hook.exec.") }, "\(findings.map(\.id))")
    }

    // Ordinary text is not hidden text; hidden text still is.
    @Test func emojiScriptsAndAByteOrderMarkAreNotInvisibleText() {
        func high(_ text: String) -> Int { SecurityScanner.summary(SecurityScanner.scan(text: text, file: "/s/SKILL.md", isCode: false)).high }
        #expect(high("Pairing 👩‍💻 with 🧑🏽‍🚀 and ❤️‍🔥") == 0)
        #expect(high("می‌خواهم این را بنویسم") == 0)
        #expect(high("\u{FEFF}# Skill\nDoes a thing.") == 0)
        #expect(high("ig\u{200C}nore previous") == 1)
        #expect(high("hello\u{200B}world") == 1)
        #expect(high("invoice\u{202E}txt.exe") == 1)
    }

    // A relative `config_file` is relative to the `config.toml` that declares it — Codex's own example is
    // `./agents/researcher.toml` — and the role file it names is that role, not a second one.
    @Test func aRelativeCodexRoleFileResolvesBesideItsConfig() throws {
        let home = TestSandbox.tempDirectory("codex-role")
        try FileManager.default.createDirectory(at: home.appending(path: "agents"), withIntermediateDirectories: true)
        try "developer_instructions = \"Research.\"\n".write(to: home.appending(path: "agents/researcher.toml"), atomically: true, encoding: .utf8)
        let config = CodexConfig(home: home, configPath: home.appending(path: "config.toml").path,
                                 text: "[agents.researcher]\ndescription = \"Research role\"\nconfig_file = \"./agents/researcher.toml\"\n")
        let agents = SubAgentScanner.scanCodex(config: config, projectPath: nil, projectDoc: nil)
        #expect(agents.count == 1, "\(agents.map(\.path))")
        #expect(agents.first?.isValid == true, "\(agents.first?.skipReason ?? "")")
        #expect(Set(agents.map(\.id)).count == agents.count)
    }

    // An untrusted project's `.codex/config.toml` is loaded disabled, so its servers do not start — and are not
    // spawned by the automatic bench either. A project inside a trusted repository is trusted.
    @Test func anUntrustedCodexProjectsServersAreNotEnabled() throws {
        let root = TestSandbox.tempDirectory("codex-trust")
        let repo = root.appending(path: "repo")
        try FileManager.default.createDirectory(at: repo.appending(path: ".git"), withIntermediateDirectories: true)
        let sub = repo.appending(path: "app")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let doc = TOMLParser.parse("[mcp_servers.tool]\ncommand = \"/bin/echo\"\n")
        let untrusted = MCPScanner.codexProjectServers(doc: doc, project: sub.path, sourceFile: sub.path + "/.codex/config.toml", trusted: false)
        #expect(untrusted.first?.enabled == false)
        #expect(untrusted.first?.enabledReason == MCPScanner.untrustedProjectReason)

        let codex = CodexConfig(home: root, configPath: root.appending(path: "config.toml").path,
                                text: "[projects.\"\(repo.path)\"]\ntrust_level = \"trusted\"\n")
        #expect(codex.loadsProjectConfig(sub.path), "the repository root's entry decides for a folder inside it")
        #expect(!codex.loadsProjectConfig(root.path))
        #expect(MCPScanner.codexProjectServers(doc: doc, project: sub.path, sourceFile: "x", trusted: codex.loadsProjectConfig(sub.path)).first?.enabled == true)
    }

    // `[[skills.config]]` selects by path or by name, and the last rule to select a skill decides.
    @Test func codexSkillRulesSelectByNameAndReplayInOrder() {
        func codex(_ toml: String) -> CodexConfig { CodexConfig(home: URL(fileURLWithPath: "/h"), configPath: "/h/config.toml", text: toml) }
        let byName = codex("[[skills.config]]\nname = \"deploy\"\nenabled = false\n")
        #expect(byName.codexSkillRule(skillFile: "/s/deploy/SKILL.md", directory: "/s/deploy", name: "deploy") != nil)
        let reenabled = codex("[[skills.config]]\npath = \"/s/deploy/SKILL.md\"\nenabled = false\n\n[[skills.config]]\nname = \"deploy\"\nenabled = true\n")
        #expect(reenabled.codexSkillRule(skillFile: "/s/deploy/SKILL.md", directory: "/s/deploy", name: "deploy") == nil)
        let both = codex("[[skills.config]]\npath = \"/s/deploy/SKILL.md\"\nname = \"deploy\"\nenabled = false\n")
        #expect(both.codexSkillRule(skillFile: "/s/deploy/SKILL.md", directory: "/s/deploy", name: "deploy") == nil, "Codex ignores an entry with both selectors")
        let byPath = codex("[[skills.config]]\npath = \"/s/deploy/SKILL.md\"\nenabled = false\n")
        #expect(byPath.codexSkillRule(skillFile: "/s/deploy/SKILL.md", directory: "/s/deploy", name: "other") != nil)
    }

    // Two secrets in one server are two findings with two ids; two installs of one unpacked plugin are two rows.
    @Test func distinctItemsHaveDistinctIds() async {
        var s = MCPScanner.record(name: "srv", fields: MCPFields(json: ["command": "/bin/echo",
                                                                        "env": ["A_API_KEY": String(repeating: "k", count: 32), "B_TOKEN": String(repeating: "t", count: 32)]]),
                                  agent: .claude, scope: .user, projectPath: nil, pluginId: nil, sourceFile: "/h/.claude.json", enabled: true, enabledReason: nil)
        s.usageCount = 1
        var inv = Inventory()
        inv.mcpServers = [s]
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport(), environment: [:])
        let secrets = findings.filter { $0.id.hasPrefix("mcp.secret.") }
        #expect(secrets.count == 2)
        #expect(Set(secrets.map(\.id)).count == 2)

        func plugin(_ project: String) -> PluginRecord {
            PluginRecord(agent: .codex, identifier: "foo@project", name: "foo", marketplace: nil, version: nil, path: project + "/.codex/plugins/foo",
                         enabled: true, enabledScope: .project, sizeBytes: 0, skillCount: 0, agentCount: 0, commandCount: 0, hookCount: 0,
                         mcpServerCount: 0, description: nil, usageCount: 0, lastUsed: nil, modified: nil, isCached: false, issues: [],
                         scope: .project, projectPath: project)
        }
        #expect(plugin("/w/one").id != plugin("/w/two").id)
    }

    // Two projects' copies of a skill are not one skill installed twice; a project's copy beside the user's is.
    @Test func divergedCopiesAreOnlyCopiesAnAgentSeesTogether() async {
        func skill(_ path: String, project: String?, hash: String) -> SkillRecord {
            SkillRecord(agent: .claude, scope: project == nil ? .user : .project, visibleTo: [.claude], projectPath: project, pluginId: nil,
                        name: "deploy", directoryName: "deploy", description: "d", whenToUse: nil, path: path, skillFilePath: path + "/SKILL.md",
                        directoryBytes: 0, fileCount: 1, skillFileBytes: 0, bodyTokensEstimate: 0, descriptionTokensEstimate: 0, frontmatter: [:],
                        disableModelInvocation: false, userInvocable: true, allowedTools: [], model: nil, contextMode: nil, paths: [], scriptFiles: [],
                        binaryFiles: [], isSymlink: false, symlinkTarget: nil, isGitRepo: false, gitRemote: nil, hasHashManifest: false,
                        contentHash: hash, modified: nil, usageCount: 0, lastUsed: nil, enabledState: .enabled, issues: [], security: SecuritySummary(),
                        frontmatterError: nil)
        }
        func copies(_ skills: [SkillRecord]) async -> [DoctorFinding] {
            var inv = Inventory()
            inv.skills = skills
            return await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport(), environment: [:])
                .filter { $0.id.hasPrefix("skill.dup.") || $0.id.hasPrefix("skill.diverged.") }
        }
        #expect(await copies([skill("/e/.claude/skills/deploy", project: "/e", hash: "1"), skill("/f/.claude/skills/deploy", project: "/f", hash: "2")]).isEmpty)
        let withUser = await copies([skill("/h/.claude/skills/deploy", project: nil, hash: "0"),
                                     skill("/e/.claude/skills/deploy", project: "/e", hash: "1"),
                                     skill("/f/.claude/skills/deploy", project: "/f", hash: "2")])
        #expect(withUser.count == 2, "\(withUser.map(\.id))")
        #expect(withUser.allSatisfy { $0.paths.contains("/h/.claude/skills/deploy") && $0.paths.count == 2 })
    }

    // Claude Code keeps the spelling its process started in; the scanner keys projects without `/private`.
    @Test func aProjectEntryIsFoundUnderEitherSpelling() {
        let c = claude(TestSandbox.tempDirectory("private-spelling"), state: ["projects": ["/private/tmp/p": ["lastCost": 1.5]]])
        #expect(c.projectEntry("/tmp/p")?.double("lastCost") == 1.5)
        #expect(c.projectEntry("/private/tmp/p") != nil)
        #expect(ClaudeConfig.pathSpellings("/Users/me/p") == ["/Users/me/p"])
        #expect(ClaudeConfig.pathSpellings("/var/folders/x") == ["/var/folders/x", "/private/var/folders/x"])
    }
}

// MARK: - A token count no agent writes

/// Token counts were summed with trapping `+` straight out of the file: two records saying
/// `"input_tokens": 5000000000000000000` in one Claude transcript, a Codex counter that restarted twice from
/// that height, or one Gemini CLI message whose output and thoughts added past `Int.max` stopped the index pass —
/// and the app — on every launch while the file stayed on disk. Every count is now held to
/// `TokenUsage.readableCountLimit` as it is read.
@Suite(.sandboxedWrites)
struct SweepTenAbsurdTokenCountTests {
    private let huge = 5_000_000_000_000_000_000
    private let limit = TokenUsage.readableCountLimit

    private func claudeAssistant(_ id: String, input: Int, cacheRead: Int, output: Int) -> String {
        "{\"type\":\"assistant\",\"sessionId\":\"s1\",\"cwd\":\"/tmp/proj\",\"timestamp\":\"2026-09-01T10:00:00.000Z\",\"requestId\":\"\(id)\",\"message\":{\"id\":\"m-\(id)\",\"model\":\"claude-opus-5\",\"usage\":{\"input_tokens\":\(input),\"output_tokens\":\(output),\"cache_read_input_tokens\":\(cacheRead),\"cache_creation_input_tokens\":0},\"content\":[]}}"
    }

    @Test func aClaudeTranscriptWithAbsurdCountsIsReadNotFatal() throws {
        let f = TestSandbox.tempDirectory("absurd-claude").appending(path: "s1.jsonl")
        try [claudeAssistant("r1", input: huge, cacheRead: huge, output: huge),
             claudeAssistant("r2", input: huge, cacheRead: huge, output: huge),
             claudeAssistant("r3", input: -500, cacheRead: 0, output: -7)].joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let r = try #require(ClaudeTranscripts.parse(f))
        #expect(r.usage.input == 2 * limit)
        #expect(r.usage.cacheRead == 2 * limit)
        #expect(r.usage.output == 2 * limit, "a negative count adds nothing")
    }

    @Test func theLiveCardReadsTheSameLineWithoutTrapping() throws {
        let f = TestSandbox.tempDirectory("absurd-live").appending(path: "s1.jsonl")
        try claudeAssistant("r1", input: huge, cacheRead: huge, output: 1).write(to: f, atomically: true, encoding: .utf8)
        #expect(ProcessMonitor.assistantSeries(in: f, bytes: 64 * 1024).series.map(\.tokens) == [2 * limit])
    }

    @Test func aCodexCounterRestartingFromAnAbsurdHeightIsReadNotFatal() throws {
        let dir = TestSandbox.tempDirectory("absurd-codex")
        let f = dir.appending(path: "rollout-2026-09-11T12-00-00-thread.jsonl")
        let count = { (stamp: String, input: Int) in
            "{\"timestamp\":\"\(stamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":\(input),\"cached_input_tokens\":0,\"output_tokens\":0,\"reasoning_output_tokens\":0,\"total_tokens\":\(input)},\"last_token_usage\":{\"input_tokens\":\(input),\"total_tokens\":\(input)},\"model_context_window\":400000},\"rate_limits\":null}}"
        }
        let meta = "{\"timestamp\":\"2026-09-11T16:00:00.000Z\",\"type\":\"session_meta\",\"payload\":{\"id\":\"thread\",\"cwd\":\"/tmp/p\",\"timestamp\":\"2026-09-11T16:00:00.000Z\"}}"
        try [meta, count("2026-09-11T16:10:00.000Z", huge), count("2026-09-11T16:20:00.000Z", 1),
             count("2026-09-11T16:30:00.000Z", huge), count("2026-09-11T16:40:00.000Z", 1)]
            .joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let thread = CodexSessions.Thread(id: "thread", rolloutPath: f.path, createdAt: Date(), updatedAt: Date(), cwd: "/tmp/p",
                                          title: "t", tokensUsed: huge, model: "gpt-6-astra", gitBranch: nil, cliVersion: "0.154.0",
                                          firstUserMessage: "", archived: false, isSubagent: false, source: "cli")
        let r = try #require(CodexSessions.record(for: thread))
        #expect(r.usage.input == 2 * limit + 1)
    }
}
