import AppKit
import SwiftUI
import Testing
@testable import Herdway

// HANDOFF_PLAN T103: fast mode and the service tier in the API-rate estimate.
//
// The transcripts here are the shape Claude Code 2.1.257–2.1.294 writes on the Mac this was built on (2026-10-12):
// `service_tier` and `inference_geo` in every assistant record's `message.usage`, `speed` only in the record written
// after the response ended (the one that also carries a `stop_reason`), and all three `null` on a `<synthetic>` error
// record. That Mac holds no fast, priority, batch or US-only request (L37), so the values under test come from the
// binary's usage schema — "standard or fast.", "standard, priority or batch." — and the prices from Anthropic's
// fast-mode and pricing pages as read on 2026-10-12.

// MARK: Fixtures

/// A key of `usage` as a record can carry it: missing, `null`, or a value.
enum UsageField: Sendable {
    case absent, null, value(String)

    func write(_ key: String, into usage: inout [String: Any]) {
        switch self {
        case .absent: break
        case .null: usage[key] = NSNull()
        case .value(let v): usage[key] = v
        }
    }
}

enum FastFixture {
    nonisolated(unsafe) private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    static func prompt(session: String = "fast-1", at: Date) -> String {
        line(["type": "user", "timestamp": iso.string(from: at), "sessionId": session, "cwd": "/work/fast", "version": "2.1.294",
              "gitBranch": "main", "parentUuid": NSNull(), "uuid": "u-\(at.timeIntervalSince1970)",
              "message": ["role": "user", "content": "Make it faster"]])
    }

    /// One assistant record. `final` is the record written after the response ended: it carries the `stop_reason`,
    /// the real `output_tokens`, and — when `speed` is not `.absent` — the `speed`. A record written while the
    /// response streamed carries a placeholder output count and no `speed`, whatever is passed.
    static func assistant(_ request: String, model: String = "claude-opus-5-5", input: Int = 1_000, output: Int = 100,
                          cacheRead: Int = 0, write5m: Int = 0, write1h: Int = 0, speed: UsageField = .value("standard"),
                          tier: UsageField = .value("standard"), geo: UsageField = .value("not_available"),
                          final: Bool = true, session: String = "fast-1", at: Date) -> String {
        var usage: [String: Any] = [
            "input_tokens": input, "output_tokens": final ? output : min(output, 3),
            "cache_read_input_tokens": cacheRead, "cache_creation_input_tokens": write5m + write1h,
            "cache_creation": ["ephemeral_5m_input_tokens": write5m, "ephemeral_1h_input_tokens": write1h],
        ]
        tier.write("service_tier", into: &usage)
        geo.write("inference_geo", into: &usage)
        if final {
            speed.write("speed", into: &usage)
            usage["output_tokens_details"] = ["thinking_tokens": 0]
            usage["server_tool_use"] = ["web_search_requests": 0, "web_fetch_requests": 0]
            usage["iterations"] = [Any]()
        }
        return line(["type": "assistant", "timestamp": iso.string(from: at), "sessionId": session, "cwd": "/work/fast",
                     "version": "2.1.294", "requestId": request, "parentUuid": "u", "uuid": "a-\(request)-\(final)-\(at.timeIntervalSince1970)",
                     "effort": "high",
                     "message": ["id": "msg_\(request)", "model": model, "role": "assistant",
                                 "stop_reason": final ? "end_turn" as Any : NSNull(),
                                 "content": [["type": "text", "text": "ok"]], "usage": usage] as [String: Any]])
    }

    /// Claude Code's own error record: no model, no tokens, and the tier keys present as `null`.
    static func synthetic(_ request: String, at: Date) -> String {
        line(["type": "assistant", "timestamp": iso.string(from: at), "sessionId": "fast-1", "cwd": "/work/fast", "version": "2.1.294",
              "requestId": request, "parentUuid": "u", "uuid": "s-\(request)", "isApiErrorMessage": true,
              "message": ["id": "msg_\(request)", "model": "<synthetic>", "role": "assistant", "stop_reason": "stop_sequence",
                          "content": [["type": "text", "text": "API Error: 529 Overloaded"]],
                          "usage": ["input_tokens": 0, "output_tokens": 0, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0,
                                    "service_tier": NSNull(), "inference_geo": NSNull(), "speed": NSNull()] as [String: Any]] as [String: Any]])
    }

    static let t0 = Date(timeIntervalSince1970: 1_791_000_000)   // 2026-10-03

    /// Writes the lines as a transcript and reads it the way the index does.
    static func parse(_ lines: [String], purpose: String = "fast-mode", name: String = "fast-1") throws -> SessionRecord {
        let dir = TestSandbox.tempDirectory(purpose).appending(path: "-work-fast")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "\(name).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        let read = ClaudeTranscripts.parseWithReadStatus(url)
        #expect(!read.readFailed)
        return try #require(read.record)
    }

    /// A session of seven requests, one of each kind the reader tells apart.
    static func tiered(at t: Date = t0) -> [String] {
        [prompt(at: t),
         assistant("r1", input: 1_000, output: 200, cacheRead: 10_000, write5m: 400, write1h: 600, speed: .value("fast"), at: t.addingTimeInterval(1)),
         assistant("r2", model: "claude-opus-5", input: 2_000, output: 100, speed: .value("fast"), at: t.addingTimeInterval(2)),
         assistant("r3", model: "claude-opus-4-8", speed: .value("fast"), geo: .value("us"), at: t.addingTimeInterval(3)),
         assistant("r4", model: "claude-sonnet-5", input: 3_000, output: 300, tier: .value("priority"), at: t.addingTimeInterval(4)),
         assistant("r5", model: "claude-haiku-4-5", input: 4_000, output: 400, cacheRead: 1_000, tier: .value("batch"), at: t.addingTimeInterval(5)),
         assistant("r6", at: t.addingTimeInterval(6)),
         assistant("r7", model: "claude-sonnet-5", geo: .value("us"), at: t.addingTimeInterval(7))]
    }

    /// What the tiered session costs, request by request, from the pages' own numbers.
    static let tieredCost = (1_000 * 8.0 + 200 * 40 + 10_000 * 0.4 + 400 * 10 + 600 * 16) / 1e6   // Opus 5.5, fast
        + (2_000 * 10.0 + 100 * 50) / 1e6                                                         // Opus 5, fast
        + (1_000 * 10.0 + 100 * 50) * 1.1 / 1e6                                                   // Opus 4.8, fast, US-only
        + (3_000 * 2.0 + 300 * 10) / 1e6                                                          // Sonnet 5, Priority Tier: standard
        + (4_000 * 1.0 + 400 * 5 + 1_000 * 0.1) * 0.5 / 1e6                                       // Haiku 4.5, batch
        + (1_000 * 4.0 + 100 * 20) / 1e6                                                          // Opus 5.5, standard
        + (1_000 * 2.0 + 100 * 10) * 1.1 / 1e6                                                    // Sonnet 5, US-only
}

/// Whether a cost is the expected one, to a millionth of a millionth of a dollar. nil is never close to anything.
func costIs(_ cost: Double?, _ expected: Double) -> Bool {
    guard let cost else { return false }
    return abs(cost - expected) < 1e-12
}

/// L37's words, and the task's: nothing T103 prints may say who pays for fast mode, or what to do about it.
let fastModeBannedWords = ["plan", "subscription", "billed", "charged", "outside", "should", "turn off"]

// MARK: - The price table

@Suite struct FastModePriceTests {
    /// Table 6's Claude rows, as they stood before the bump: input, output, cache read, 5-minute write, 1-hour write —
    /// but for Claude Sonnet 5.5's cache reads, which table 6 had at $0.20 and the vendor's page prints at $0.10.
    private static let table6: [(String, [Double])] = [
        ("claude-fable-5-1", [10, 50, 0.25, 12.5, 20]), ("claude-mythos-5-1", [10, 50, 0.25, 12.5, 20]),
        ("claude-mythos-5", [10, 50, 1, 12.5, 20]), ("claude-fable-5", [10, 50, 1, 12.5, 20]),
        ("claude-opus-5-5", [4, 20, 0.2, 5, 8]), ("claude-opus-5", [5, 25, 0.5, 6.25, 10]),
        ("claude-opus-4-8", [5, 25, 0.5, 6.25, 10]), ("claude-opus-4-7", [5, 25, 0.5, 6.25, 10]),
        ("claude-opus-4-6", [5, 25, 0.5, 6.25, 10]), ("claude-opus-4-5", [5, 25, 0.5, 6.25, 10]),
        ("claude-opus-4-1", [15, 75, 1.5, 18.75, 30]), ("claude-opus-4", [15, 75, 1.5, 18.75, 30]),
        ("claude-sonnet-5-5", [2, 10, 0.1, 2.5, 4]), ("claude-sonnet-5", [2, 10, 0.2, 2.5, 4]),
        ("claude-sonnet-4-6", [3, 15, 0.3, 3.75, 6]), ("claude-sonnet-4-5", [3, 15, 0.3, 3.75, 6]),
        ("claude-sonnet-4", [3, 15, 0.3, 3.75, 6]), ("claude-haiku-5-5", [0.1, 0.5, 0.01, 0.125, 0.2]),
        ("claude-haiku-4-5", [1, 5, 0.1, 1.25, 2]), ("claude-3-7-sonnet", [3, 15, 0.3, 3.75, 6]),
        ("claude-3-5-sonnet", [3, 15, 0.3, 3.75, 6]), ("claude-3-5-haiku", [0.8, 4, 0.08, 1, 1.6]),
        ("gpt-6-sol", [2, 10, 0.2, 2.5, 2.5]), ("gpt-5.5", [5, 30, 0.5, 5, 5]), ("gemini-3-pro", [2, 12, 0.2, 2, 2]),
    ]

    /// The bump added rows and moved one: a standard request is priced by the row table 6 gave it, except that Claude
    /// Sonnet 5.5's cache reads are the published $0.10 — "Claude Sonnet 5.5 | $2 / MTok | $2.50 / MTok | $4 / MTok |
    /// $0.10 / MTok | $10 / MTok", 0.05× the base input price as for Claude Opus 5.5 (the pricing page, read 2026-10-12).
    @Test func oneStandardRowMovedWithTheBump() throws {
        #expect(Pricing.tableVersion >= 7, "the fast rows are a price edit, and a price edit moves the version")
        for (model, rates) in Self.table6 {
            let p = try #require(Pricing.price(for: model), "\(model)")
            #expect([p.input, p.output, p.cacheRead, p.cacheWrite5m, p.cacheWrite1h] == rates, "\(model)")
        }
        // The two models the page prices cache reads at a twentieth of input, and no other.
        for (model, rates) in Self.table6 where model.hasPrefix("claude-") {
            let twentieth = abs(rates[2] - rates[0] * 0.05) < 1e-12
            #expect(twentieth == ["claude-opus-5-5", "claude-sonnet-5-5"].contains(model), "\(model)")
        }
        #expect(costIs(Pricing.cost(model: "claude-sonnet-5-5", input: 0, output: 0, cacheRead: 1_000_000, cacheWrite5m: 0, cacheWrite1h: 0), 0.10))
    }

    /// Only the three models both pages price: "Claude Opus 5.5 | $8 / MTok | $40 / MTok" and "Claude Opus 5 / Claude
    /// Opus 4.8 | $10 / MTok | $50 / MTok", with the cache multipliers on top — 1.25×, 2×, and 0.1× (0.05× on Opus 5.5).
    @Test func fastRowsAreTheOnesThePagesState() throws {
        let opus55 = try #require(Pricing.fastPrice(for: "claude-opus-5-5"))
        #expect([opus55.input, opus55.output, opus55.cacheWrite5m, opus55.cacheWrite1h, opus55.cacheRead] == [8, 40, 10, 16, 0.4])
        for model in ["claude-opus-5", "claude-opus-4-8"] {
            let p = try #require(Pricing.fastPrice(for: model), "\(model)")
            #expect([p.input, p.output, p.cacheWrite5m, p.cacheWrite1h, p.cacheRead] == [10, 50, 12.5, 20, 1], "\(model)")
        }
        // The same model under the names a transcript gives it.
        #expect(Pricing.fastPrice(for: "claude-opus-5-5[1m]") == opus55)
        #expect(Pricing.fastPrice(for: "claude-opus-5-5-20260922") == opus55)
        #expect(Pricing.fastPrice(for: "anthropic/claude-opus-5-5") == opus55)
        #expect(Pricing.fastPrice(for: "claude-opus-5-20260301")?.input == 10)
    }

    /// "Fast mode is not available on Claude Opus 4.7 … or Claude Opus 4.6", and no other model is in the table: a
    /// fast request on any of them has no published price, which is nil and never the standard row.
    @Test func noOtherModelHasAFastPrice() {
        for model in ["claude-opus-4-7", "claude-opus-4-6", "claude-opus-4-5", "claude-sonnet-5-5", "claude-sonnet-5", "claude-haiku-5-5",
                      "claude-fable-5-1", "claude-mythos-5", "gpt-6-sol", "gemini-3-pro", "claude-opus-6", "claude-opus-5-6", "unknown", ""] {
            #expect(Pricing.fastPrice(for: model) == nil, "\(model)")
            #expect(Pricing.cost(model: model, usage: TokenUsage(input: 1_000, output: 100), fast: true, batch: false, usInference: false) == nil, "\(model)")
        }
    }

    @Test func eachTierIsPricedAsThePagesStateIt() throws {
        let u = TokenUsage(input: 1_000, output: 200, cacheRead: 10_000, cacheWrite5m: 400, cacheWrite1h: 600)
        func cost(_ model: String, fast: Bool = false, batch: Bool = false, us: Bool = false) -> Double? {
            Pricing.cost(model: model, usage: u, fast: fast, batch: batch, usInference: us)
        }
        let standard = try #require(cost("claude-opus-5-5"))
        #expect(costIs(standard, 0.0168))                                          // 4 000 + 4 000 + 2 000 + 2 000 + 4 800 micro-dollars
        #expect(costIs(cost("claude-opus-5-5", fast: true), 0.0336))               // 8 000 + 8 000 + 4 000 + 4 000 + 9 600
        #expect(costIs(cost("claude-opus-5-5", fast: true), 2 * standard), "twice the standard rate on every token, today")
        #expect(costIs(cost("claude-opus-5", fast: true), 0.047))                  // 10 000 + 10 000 + 10 000 + 5 000 + 12 000
        #expect(costIs(cost("claude-opus-4-8", fast: true), 0.047))
        #expect(costIs(cost("claude-opus-5-5", batch: true), standard / 2), "a 50% discount")
        #expect(costIs(cost("claude-opus-5-5", us: true), standard * 1.1), "a 1.1x multiplier on all token pricing categories")
        #expect(costIs(cost("claude-opus-5-5", fast: true, us: true), 0.0336 * 1.1), "data residency on top of fast mode")
        let haiku = try #require(cost("claude-haiku-4-5"))
        #expect(costIs(cost("claude-haiku-4-5", batch: true, us: true), haiku * 0.55))
        #expect(cost("claude-opus-5-5", fast: true, batch: true) == nil, "\"Fast mode is not available with the Batch API\": no page prices the pair")
        #expect(cost("no-such-model", batch: true) == nil && cost("no-such-model", us: true) == nil)
    }

    /// The standard path is the old function and nothing else: the same bits, for every row and a spread of counts.
    @Test func aStandardRequestCostsExactlyWhatItDid() {
        let usages = [TokenUsage(), TokenUsage(input: 1), TokenUsage(input: 1_234_567, output: 89_012, cacheRead: 345_678_901, cacheWrite5m: 23_456, cacheWrite1h: 7_891),
                      TokenUsage(input: 3, output: 7, cacheRead: 11, cacheWrite5m: 13, cacheWrite1h: 17), TokenUsage(output: 999_999_999)]
        for (model, _) in Self.table6 + [("unknown-model", []), ("<synthetic>", []), ("gpt-5.3-codex-spark", [])] {
            for u in usages {
                // But for a request past a model's long-prompt line, billed at that model's long rates since 2026-12-13
                // (`HaikuLongPromptTests`); only Claude Haiku 5.5 has one.
                if Pricing.longPromptPrice(for: model, usage: u) != nil { #expect(model == "claude-haiku-5-5"); continue }
                let before = Pricing.cost(model: model, input: u.input, output: u.output, cacheRead: u.cacheRead, cacheWrite5m: u.cacheWrite5m, cacheWrite1h: u.cacheWrite1h)
                let now = Pricing.cost(model: model, usage: u, fast: false, batch: false, usInference: false)
                #expect(before?.bitPattern == now?.bitPattern, "\(model) \(u)")
                #expect(RequestTier().cost(model: model, usage: u)?.bitPattern == before?.bitPattern)
                #expect(RequestTier(usage: ["speed": "standard", "service_tier": "priority", "inference_geo": "global"]).cost(model: model, usage: u)?.bitPattern == before?.bitPattern)
            }
        }
    }
}

// MARK: - The reader

@Suite(.sandboxedWrites)
struct FastModeReaderTests {
    private let t = FastFixture.t0

    @Test func aRecordsUsageNamesWhatItNamesAndNothingElse() {
        let named = RequestTier(usage: ["speed": "fast", "service_tier": "priority", "inference_geo": "us"])
        #expect(named.isFast && named.isPriority && named.isUSInference && !named.isBatch)
        let nulls = RequestTier(usage: ["speed": NSNull(), "service_tier": NSNull(), "inference_geo": NSNull()])
        #expect(nulls == RequestTier(), "null names nothing")
        #expect(RequestTier(usage: ["speed": 1, "service_tier": true, "inference_geo": ["us"]]) == RequestTier(), "nor does a value of another type")
        #expect(RequestTier(usage: ["speed": "", "service_tier": "batch"]).speed == nil)
        #expect(!RequestTier(usage: ["speed": "FAST"]).isFast && !RequestTier(usage: ["speed": "faster"]).isFast, "the schema's own spelling only")
        // A later record of the request that names nothing erases nothing; one that names something replaces it.
        var tier = RequestTier(usage: ["service_tier": "standard", "inference_geo": "global"])
        tier.note(RequestTier(usage: ["speed": "fast", "service_tier": "standard", "inference_geo": "global"]))
        tier.note(RequestTier(usage: ["service_tier": "standard"]))
        #expect(tier.isFast && tier.inferenceGeo == "global")
    }

    /// Fast, priority, batch and US-only requests, each priced at the tier it ran in, each counted once.
    @Test func eachRequestIsPricedAtTheTierItRanIn() throws {
        let r = try FastFixture.parse(FastFixture.tiered())
        #expect(r.turns == 7)
        #expect(r.speedRequests == 7 && r.fastRequests == 3)
        #expect(r.priorityRequests == 1 && r.batchRequests == 1)
        #expect(r.usInferenceRequests == 2 && r.fastUnpricedRequests == nil)
        let cost = try #require(r.costEstimate)
        #expect(costIs(cost, FastFixture.tieredCost), "\(cost) against \(FastFixture.tieredCost)")
        #expect(abs(cost - 0.09645) < 1e-9)
        #expect(r.costSource == .estimated)
        #expect(r.costSourceNote == "estimated at public API rates; 3 requests ran in fast mode, at the fast-mode rate Anthropic publishes for their model; "
                + "1 request ran in the batch tier, at half the API rate; 2 requests ran with US-only inference, at 1.1 times the API rate; "
                + "1 request ran in the Priority Tier, which has no published per-token price and is priced here at the standard rate")
        // The same tokens at standard speed cost less: the estimate no longer under-reports a fast session.
        let standard = try FastFixture.parse(FastFixture.tiered().map { $0.replacingOccurrences(of: #""speed":"fast""#, with: #""speed":"standard""#) }, name: "standard")
        let standardCost = try #require(standard.costEstimate)
        #expect(standardCost < cost && standard.fastRequests == 0 && standard.usage == r.usage)
    }

    /// One request writes several assistant records with one `requestId`, and only the last names a speed.
    @Test func aRequestIsCountedOnceHoweverManyRecordsItWrote() throws {
        var lines = [FastFixture.prompt(at: t)]
        for i in 0..<5 { lines.append(FastFixture.assistant("long", output: 900, speed: .value("fast"), final: false, at: t.addingTimeInterval(Double(i + 1)))) }
        lines.append(FastFixture.assistant("long", output: 900, speed: .value("fast"), at: t.addingTimeInterval(7)))
        lines.append(FastFixture.assistant("short", final: false, at: t.addingTimeInterval(8)))
        lines.append(FastFixture.assistant("short", at: t.addingTimeInterval(9)))
        // The final record first and a streaming-shaped one after it: the later record names no speed and erases none.
        lines.append(FastFixture.assistant("odd", output: 50, speed: .value("fast"), at: t.addingTimeInterval(10)))
        lines.append(FastFixture.assistant("odd", output: 50, final: false, at: t.addingTimeInterval(11)))
        let r = try FastFixture.parse(lines)
        #expect(r.turns == 3, "three requests in ten records")
        #expect(r.speedRequests == 3 && r.fastRequests == 2)
        #expect(r.priorityRequests == 0 && r.batchRequests == 0, "named on every record, and never either")
        let long = (1_000 * 8.0 + 900 * 40) / 1e6, short = (1_000 * 4.0 + 100 * 20) / 1e6, odd = (1_000 * 8.0 + 50 * 40) / 1e6
        #expect(costIs(r.costEstimate, long + short + odd))
        #expect(r.costSourceNote.hasSuffix("; 2 requests ran in fast mode, at the fast-mode rate Anthropic publishes for their model"))
    }

    /// A fast request on a model with no fast row: no estimate, and the note says why, with the count.
    @Test func aFastRequestWithNoPublishedPriceMakesTheEstimateNA() throws {
        let r = try FastFixture.parse([
            FastFixture.prompt(at: t),
            FastFixture.assistant("a", model: "claude-opus-4-7", speed: .value("fast"), at: t.addingTimeInterval(1)),
            FastFixture.assistant("b", model: "claude-opus-4-6", speed: .value("fast"), at: t.addingTimeInterval(2)),
            FastFixture.assistant("c", model: "claude-sonnet-5-5", speed: .value("fast"), at: t.addingTimeInterval(3)),
            FastFixture.assistant("d", speed: .value("fast"), at: t.addingTimeInterval(4)),
            FastFixture.assistant("e", at: t.addingTimeInterval(5)),
        ])
        #expect(r.costEstimate == nil && r.costSource == .unavailable, "never the standard rate, and never a rate no page prints")
        #expect(r.fastRequests == 4 && r.fastUnpricedRequests == 3 && r.speedRequests == 5)
        #expect(r.costSourceNote == "no estimate: 3 requests ran in fast mode on a model with no published fast-mode price")
        #expect(FastModeCopy.unpricedLabel(r) == "n/a (no published fast-mode price)")
        #expect(SessionInspector.costNote(for: r) == r.costSourceNote)

        // One such request is enough, and is said in the singular.
        let one = try FastFixture.parse([FastFixture.assistant("a", model: "claude-opus-4-7", speed: .value("fast"), at: t),
                                         FastFixture.assistant("b", at: t.addingTimeInterval(1))], name: "one")
        #expect(one.costSourceNote == "no estimate: 1 request ran in fast mode on a model with no published fast-mode price")

        // A fast request that spent nothing cannot unprice a session, as a `<synthetic>` record cannot.
        let free = try FastFixture.parse([FastFixture.assistant("a", model: "claude-opus-4-7", input: 0, output: 0, speed: .value("fast"), at: t),
                                          FastFixture.assistant("b", at: t.addingTimeInterval(1))], name: "free")
        #expect(free.costEstimate != nil && free.fastRequests == 1 && free.fastUnpricedRequests == nil)

        // A model with no row at all is unpriced for the older reason, and the note keeps the older words.
        let unknown = try FastFixture.parse([FastFixture.assistant("a", model: "claude-next-9", speed: .value("fast"), at: t)], name: "unknown")
        #expect(unknown.costEstimate == nil && unknown.fastUnpricedRequests == nil)
        #expect(unknown.costSourceNote == "no price for this model" && FastModeCopy.unpricedLabel(unknown) == "n/a (model not in price table)")

        // Fast and batch at once: the fast-mode page says the pair does not exist, so no page prices it.
        let pair = try FastFixture.parse([FastFixture.assistant("a", speed: .value("fast"), tier: .value("batch"), at: t)], name: "pair")
        #expect(pair.costEstimate == nil && pair.fastUnpricedRequests == 1 && pair.batchRequests == 1)
    }

    /// No record carries the key: nil, which is "not recorded" — not 0, which is "recorded, and never fast".
    @Test func aSessionThatNamesNoSpeedIsNotRecorded() throws {
        let silent = try FastFixture.parse([
            FastFixture.prompt(at: t),
            FastFixture.assistant("a", speed: .absent, at: t.addingTimeInterval(1)),
            FastFixture.assistant("b", speed: .absent, final: false, at: t.addingTimeInterval(2)),
        ])
        #expect(silent.fastRequests == nil && silent.speedRequests == nil && silent.fastUnpricedRequests == nil)
        #expect(silent.priorityRequests == 0 && silent.batchRequests == 0, "the service tier is named, and is standard")
        #expect(silent.costSourceNote == "estimated at public API rates", "the note claims nothing about a speed nobody recorded")
        let asStandard: Double = (2 * 1_000 * 4.0 + (100 + 3) * 20.0) / 1e6
        #expect(costIs(silent.costEstimate, asStandard), "priced at the standard rate, as before")

        let older = try FastFixture.parse([FastFixture.assistant("a", speed: .absent, tier: .absent, geo: .absent, at: t)], name: "older")
        #expect(older.fastRequests == nil && older.priorityRequests == nil && older.batchRequests == nil && older.usInferenceRequests == nil)

        let recorded = try FastFixture.parse([FastFixture.assistant("a", at: t)], name: "recorded")
        #expect(recorded.fastRequests == 0 && recorded.speedRequests == 1, "recorded, and standard: a count of none")

        // Claude Code's own error record carries the keys as null, and names nothing.
        let synthetic = try FastFixture.parse([FastFixture.synthetic("err", at: t)], name: "synthetic")
        #expect(synthetic.fastRequests == nil && synthetic.priorityRequests == nil && synthetic.speedRequests == nil)

        // On the Switches row a window of such sessions reads "not recorded", with the reason beside it.
        let row = SwitchInventory.fastModeRow(claude: FastModeSwitchTests.config([:]), records: [FastModeSwitchTests.recent(silent)], now: Date())
        #expect(row.effective == nil && row.effectiveDisplay == "not recorded")
        #expect(row.effectiveGap == "1 Claude Code session or spawned run of the last 7 days made requests and recorded a speed for none of them.")
    }

    /// A session whose requests all ran at standard speed is priced to the cent as before — to the bit, in fact:
    /// the same requests through the function the reader called before the tiers were read, summed in the same order.
    @Test func aStandardSessionIsPricedAsBefore() throws {
        let requests: [(String, String, TokenUsage)] = [
            ("r1", "claude-opus-5-5", TokenUsage(input: 12, output: 3_456, cacheRead: 789_012, cacheWrite5m: 3_456, cacheWrite1h: 78_901)),
            ("r2", "claude-opus-5-5", TokenUsage(input: 7, output: 211, cacheRead: 871_369)),
            ("r3", "claude-haiku-5-5", TokenUsage(input: 4_321, output: 99, cacheRead: 17)),
            ("r4", "claude-fable-5-1", TokenUsage(input: 1, output: 31_999, cacheRead: 199_999, cacheWrite5m: 1)),
            ("r5", "claude-sonnet-5", TokenUsage(input: 33, output: 1, cacheRead: 2, cacheWrite1h: 5)),
        ]
        var lines = [FastFixture.prompt(at: t)]
        var before = 0.0
        for (i, (id, model, u)) in requests.enumerated() {
            // Two streaming records and the final one, as a real request is written; r5 never wrote a speed at all.
            for part in 0..<2 {
                lines.append(FastFixture.assistant(id, model: model, input: u.input, output: u.output, cacheRead: u.cacheRead, write5m: u.cacheWrite5m,
                                                   write1h: u.cacheWrite1h, geo: .value(i % 2 == 0 ? "global" : "not_available"), final: false,
                                                   at: t.addingTimeInterval(Double(i * 10 + part))))
            }
            lines.append(FastFixture.assistant(id, model: model, input: u.input, output: u.output, cacheRead: u.cacheRead, write5m: u.cacheWrite5m,
                                               write1h: u.cacheWrite1h, speed: id == "r5" ? .absent : .value("standard"),
                                               geo: .value(i % 2 == 0 ? "global" : "not_available"), at: t.addingTimeInterval(Double(i * 10 + 5))))
            before += try #require(Pricing.cost(model: model, input: u.input, output: u.output, cacheRead: u.cacheRead, cacheWrite5m: u.cacheWrite5m, cacheWrite1h: u.cacheWrite1h))
        }
        let r = try FastFixture.parse(lines)
        #expect(r.turns == 5 && r.fastRequests == 0 && r.speedRequests == 4)
        #expect(r.costEstimate?.bitPattern == before.bitPattern, "\(String(describing: r.costEstimate)) against \(before)")
        #expect(Format.usd(try #require(r.costEstimate)) == Format.usd(before))
        // And by hand for the first request alone, from table 6's row: 48 + 69 120 + 157 802.4 + 17 280 + 631 208 micro-dollars.
        let first = try FastFixture.parse(Array(lines.prefix(4)), name: "first")
        #expect(costIs(first.costEstimate, 0.8754584))
        #expect(r.costSourceNote == "estimated at public API rates", "nothing to say about a session that ran as standard")
    }

    /// A cache written before the fields existed holds none of their keys, and still decodes — as nil.
    @Test func aRecordWrittenBeforeTheFieldsStillDecodes() throws {
        var r = try FastFixture.parse(FastFixture.tiered())
        let full = try JSONEncoder().encode(r)
        #expect(try JSONDecoder().decode(SessionRecord.self, from: full) == r)
        var object = try #require(try JSONSerialization.jsonObject(with: full) as? [String: Any])
        let keys = ["fastRequests", "priorityRequests", "batchRequests", "speedRequests", "fastUnpricedRequests", "usInferenceRequests"]
        #expect(keys.filter { object[$0] != nil } == ["fastRequests", "priorityRequests", "batchRequests", "speedRequests", "usInferenceRequests"])
        for k in keys { object[k] = nil }
        let older = try JSONDecoder().decode(SessionRecord.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.fastRequests == nil && older.priorityRequests == nil && older.batchRequests == nil && older.speedRequests == nil)
        r.fastRequests = nil; r.priorityRequests = nil; r.batchRequests = nil; r.speedRequests = nil; r.usInferenceRequests = nil
        #expect(older == r)
    }
}

// MARK: - The cache

/// `Pricing.tableVersion` gates the session cache in `SessionIndexer.classifyCache`: a cache priced with another table
/// is refused whole (`.priceTable`) and the pass that follows stamps the table it priced with. So the bump to 7 costs
/// one re-index — the first launch — and not one per launch.
@Suite(.sandboxedWrites)
struct FastModeCacheTests {
    private func indexer(_ home: URL) -> SessionIndexer {
        TestSandbox.sessionIndexer(cacheDirectory: home.appending(path: "cache"), claudeProjectsRoot: home.appending(path: "claude/projects"),
                       codexHome: home.appending(path: "none/codex"), antigravityRoots: [home.appending(path: "none/antigravity")],
                       openCodeDatabase: home.appending(path: "none/oc.db"), copilotDatabase: home.appending(path: "none/cp.db"),
                       cursorUserDirectory: home.appending(path: "none-cursor"), audit: .off)
    }

    @Test func theTableBumpReIndexesOnce() async throws {
        let home = TestSandbox.tempDirectory("fast-table-bump")
        let projects = home.appending(path: "claude/projects/-work-fast")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appending(path: "cache"), withIntermediateDirectories: true)
        let transcript = projects.appending(path: "fast-1.jsonl")
        try (FastFixture.tiered(at: Date().addingTimeInterval(-3_600)).joined(separator: "\n") + "\n").write(to: transcript, atomically: true, encoding: .utf8)
        let cacheFile = home.appending(path: "cache/\(SessionIndexer.cacheFileName)")

        // The cache as table 6 left it: the same build, the same unchanged transcript, the old table's number.
        let built = await indexer(home).pass(previous: SessionIndex(), historyDays: 30, progress: { _ in })
        let truth = try #require(built.index.sessions.first { $0.sessionId == "fast-1" })
        #expect(costIs(truth.costEstimate, FastFixture.tieredCost))
        var old = try #require(SessionIndexer.adoptableCache(try Data(contentsOf: cacheFile)))
        old.priceTableVersion = Pricing.tableVersion - 1
        for i in old.sessions.indices { old.sessions[i].costEstimate = 123.45; old.sessions[i].fastRequests = nil }
        try #require(SessionIndexer.encodeCache(old)).write(to: cacheFile, options: [.atomic])

        // The first launch on table 7 refuses it, says why, and reads the transcript again.
        let first = indexer(home)
        #expect(await first.loadCache() == nil)
        #expect(await first.lastCacheRefusal == .priceTable)
        let repriced = await first.pass(previous: SessionIndex(), historyDays: 30, progress: { _ in })
        #expect(repriced.refusedCache == .priceTable && repriced.reindexed == 1 && repriced.reused == 0, "\(repriced.detail)")
        #expect(repriced.detail.contains("priced with an older table"))
        let again = try #require(repriced.index.sessions.first { $0.sessionId == "fast-1" })
        #expect(again.costEstimate?.bitPattern == truth.costEstimate?.bitPattern && again.fastRequests == 3, "priced by this table, not restored")
        #expect(repriced.index.priceTableVersion == Pricing.tableVersion)

        // The launch after it adopts what that pass wrote: nothing is read twice.
        let second = indexer(home)
        let adopted = try #require(await second.loadCache())
        #expect(await second.lastCacheRefusal == nil && adopted.priceTableVersion == Pricing.tableVersion)
        let reused = await second.pass(previous: adopted, historyDays: 30, progress: { _ in })
        #expect(reused.refusedCache == nil && reused.reindexed == 0 && reused.reused == 1, "\(reused.detail)")
        #expect(reused.index.sessions.first { $0.sessionId == "fast-1" }?.costEstimate?.bitPattern == truth.costEstimate?.bitPattern)
    }
}

// MARK: - The Switches row

@Suite(.sandboxedWrites)
struct FastModeSwitchTests {
    static func config(_ user: [String: Any], local: [String: Any] = [:]) -> ClaudeConfig {
        let home = TestSandbox.tempDirectory("fast-switch")
        return ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path, userSettings: user, state: [:], localSettings: local)
    }

    /// The record, moved to an hour ago so it sits inside the row's window.
    static func recent(_ record: SessionRecord, hoursAgo: Double = 1, now: Date = Date()) -> SessionRecord {
        var r = record
        r.startedAt = now.addingTimeInterval(-hoursAgo * 3_600 - 600)
        r.endedAt = now.addingTimeInterval(-hoursAgo * 3_600)
        return r
    }

    static func session(_ id: String, requests: Int?, fast: Int?, hoursAgo: Double = 1, parent: String? = nil, agent: AgentKind = .claude, now: Date) -> SessionRecord {
        var r = ActivityFixtures.record(id, agent: agent, at: now.addingTimeInterval(-hoursAgo * 3_600 - 600), minutes: 10, parent: parent)
        r.turns = max(requests ?? 4, 1)
        r.speedRequests = requests
        r.fastRequests = fast
        return r
    }

    @Test func theRowPairsTheFileWithTheWeeksRequests() {
        let now = Date()
        let records = [Self.session("a", requests: 25, fast: 12, now: now),
                       Self.session("b", requests: 10, fast: 0, hoursAgo: 30, now: now),
                       Self.session("run", requests: 5, fast: 0, parent: "a", now: now),               // a spawned run's requests are requests
                       Self.session("old", requests: 400, fast: 400, hoursAgo: 24 * 8, now: now),      // outside the week
                       Self.session("codex", requests: 90, fast: 90, agent: .codex, now: now)]         // not Claude Code's switch
        let usage = FastModeUsage.measure(records, now: now)
        #expect(usage == FastModeUsage(requests: 40, fast: 12, recordsWithoutSpeed: 0))
        let row = SwitchInventory.fastModeRow(claude: Self.config(["fastMode": true]), records: records, now: now)
        #expect(row.title == "Fast mode" && row.key == "fastMode" && row.agent == .claude)
        #expect(row.configured == "on" && row.configuredDisplay == "on")
        #expect(row.effective == "12 of 40 requests ran in fast mode (sessions of the last 7 days)")
        #expect(row.effectiveSource == "the `speed` Claude Code writes in each request's `usage` once the response has ended, in your sessions and the runs they spawned")
        #expect(row.effectiveGap == nil)
        #expect(row.sourceFile?.hasSuffix("/settings.json") == true)
        #expect(row.agreement == .notComparable, "a switch as it stands against a week of requests is two readings, not a disagreement")
        #expect(row.agreementDetail == nil, "the generic sentence stands; the note says why nothing is compared")
        #expect(row.note == "The file is the switch as it stands now; the requests are those of the last 7 days, so Herdway shows both and compares neither. "
                + "/fast writes this key to your user settings; a project's settings file or a managed policy can set it too, and Herdway reads neither for this row.")
    }

    @Test func theConfiguredSideSaysWhatTheFileSays() {
        let now = Date()
        func row(_ user: [String: Any], local: [String: Any] = [:]) -> SwitchRecord {
            SwitchInventory.fastModeRow(claude: Self.config(user, local: local), records: [], now: now)
        }
        #expect(row([:]).configured == nil && row([:]).configuredDisplay == "off (default; not set)", "\"When absent or false, fast mode is off.\"")
        #expect(row(["fastMode": false]).configuredDisplay == "off")
        #expect(row(["fastMode": true, "fastModePerSessionOptIn": true]).configuredDisplay == "on, and each session starts with it off (fastModePerSessionOptIn)")
        #expect(row(["fastMode": true, "fastModePerSessionOptIn": false]).configuredDisplay == "on")
        // `settings.local.json` wins over `settings.json`, and the row names the file that carried the value.
        let local = row(["fastMode": true], local: ["fastMode": false])
        #expect(local.configuredDisplay == "off" && local.sourceFile?.hasSuffix("/settings.local.json") == true)
        #expect(row(["fastMode": "yes"]).configured == nil, "the key is a boolean; anything else sets nothing")
        // Nothing indexed: not recorded, and the row says why.
        #expect(row([:]).effectiveDisplay == "not recorded")
        #expect(row([:]).effectiveGap == "No Claude Code request in the last 7 days recorded a speed.")
    }

    @Test func recordsThatNamedNoSpeedAreCountedApart() {
        let now = Date()
        let records = [Self.session("a", requests: 40, fast: 0, now: now), Self.session("silent", requests: nil, fast: nil, now: now),
                       Self.session("silent-run", requests: nil, fast: nil, parent: "a", now: now)]
        let row = SwitchInventory.fastModeRow(claude: Self.config([:]), records: records, now: now)
        #expect(row.effective == "0 of 40 requests ran in fast mode (sessions of the last 7 days) · 2 more sessions or spawned runs recorded no speed")
        let one = SwitchInventory.fastModeRow(claude: Self.config([:]), records: [Self.session("a", requests: 1, fast: 1, now: now),
                                                                                    Self.session("s", requests: nil, fast: nil, now: now)], now: now)
        #expect(one.effective == "1 of 1 request ran in fast mode (sessions of the last 7 days) · 1 more session or spawned run recorded no speed")
        let none = SwitchInventory.fastModeRow(claude: Self.config([:]), records: Array(records.dropFirst()), now: now)
        #expect(none.effective == nil)
        #expect(none.effectiveGap == "2 Claude Code sessions or spawned runs of the last 7 days made requests and recorded a speed for none of them.")
        // A real week is thousands of requests, and reads as a number.
        let busy = SwitchInventory.fastModeRow(claude: Self.config([:]), records: [Self.session("a", requests: 41_250, fast: 1_200, now: now)], now: now)
        #expect(busy.effective == "\(1_200.formatted()) of \(41_250.formatted()) requests ran in fast mode (sessions of the last 7 days)")
    }

    /// The row is in the list the Switches view draws, once, for an installed Claude Code — and not for Codex alone.
    @Test func theRowIsInTheSwitchList() {
        let now = Date()
        var index = SessionIndex()
        index.sessions = [Self.session("a", requests: 8, fast: 2, now: now)]
        let claude = Self.config(["fastMode": true])
        let codex = CodexConfig(home: claude.home.appending(path: "codex"), configPath: claude.home.appending(path: "codex/config.toml").path, text: "")
        func rows(_ kind: AgentKind) -> [SwitchRecord] {
            SwitchInventory.build(inventory: Inventory(agents: [AgentStatus(kind: kind, homeExists: true, cliPath: "/usr/bin/x", version: "1", homePath: "/x",
                                                                            dataSizeBytes: 0, lastActivity: nil)]),
                                  sessions: kind == .claude ? index : SessionIndex(), bench: [:], forecasts: [:], claude: claude, codex: codex, environment: [:])
        }
        let mine = rows(.claude).filter { $0.key == "fastMode" }
        #expect(mine.count == 1 && mine.first?.effective == "2 of 8 requests ran in fast mode (sessions of the last 7 days)")
        #expect(Set(rows(.claude).map(\.id)).count == rows(.claude).count, "no two rows share an id")
        #expect(rows(.claude).last { $0.agent == .claude }?.key == "fastMode", "after Permission mode, as the last of Claude Code's own switches")
        #expect(!rows(.codex).contains { $0.key == "fastMode" })
    }
}

// MARK: - The words

@Suite(.sandboxedWrites)
struct FastModeCopyTests {
    /// Every session shape the cost note can be asked about: each cost source, and each count at none, one and many.
    static func sessions() -> [SessionRecord] {
        var out: [SessionRecord] = []
        let now = Date()
        for (estimate, vendor, children) in [(1.5 as Double?, nil as Double?, 0), (1.5, 2.0, 0), (1.5, nil, 2), (nil, nil, 0), (nil, 2.0, 0)] {
            for fast in [nil, 0, 1, 12] as [Int?] {
                for unpriced in [nil, 1, 3] as [Int?] {
                    for other in [nil, 0, 1, 5] as [Int?] {
                        var s = ActivityFixtures.record("copy-\(out.count)", agent: .claude, at: now.addingTimeInterval(-3_600))
                        s.costEstimate = estimate
                        s.vendorCostUSD = vendor
                        s.childCount = children
                        s.speedRequests = fast.map { max($0, 1) + 20 }
                        s.fastRequests = fast.map { $0 + (unpriced ?? 0) }
                        s.fastUnpricedRequests = fast == nil ? nil : unpriced
                        s.priorityRequests = other
                        s.batchRequests = other
                        s.usInferenceRequests = other == 0 ? nil : other
                        out.append(s)
                    }
                }
            }
        }
        return out
    }

    /// Every sentence T103 can print: the cost note in each state, and every string of the Switches row.
    static func everySentence() -> [String] {
        var out: [String] = []
        for s in sessions() {
            out.append(s.costSourceNote)
            out.append(SessionInspector.costNote(for: s))
            out.append(FastModeCopy.costClause(s, pricedHere: true))
            out.append(FastModeCopy.costClause(s, pricedHere: false))
            out.append(FastModeCopy.unpricedLabel(s))
            if let note = FastModeCopy.unpricedNote(s) { out.append(note) }
        }
        let now = Date()
        for user in [[:], ["fastMode": true], ["fastMode": false], ["fastMode": true, "fastModePerSessionOptIn": true]] as [[String: Any]] {
            for records in [[], [FastModeSwitchTests.session("a", requests: 40, fast: 12, now: now)],
                            [FastModeSwitchTests.session("a", requests: 1, fast: 0, now: now), FastModeSwitchTests.session("b", requests: nil, fast: nil, now: now)],
                            [FastModeSwitchTests.session("b", requests: nil, fast: nil, now: now)],
                            [FastModeSwitchTests.session("b", requests: nil, fast: nil, now: now), FastModeSwitchTests.session("c", requests: nil, fast: nil, now: now)]] {
                let row = SwitchInventory.fastModeRow(claude: FastModeSwitchTests.config(user), records: records, now: now)
                out += [row.title, row.key, row.effect, row.configuredDisplay, row.effectiveDisplay]
                out += [row.effectiveSource, row.effectiveGap, row.note, row.agreementDetail].compactMap { $0 }
            }
        }
        return out.filter { !$0.isEmpty }
    }

    /// L37: whether anyone pays for fast mode beyond their usual terms is unverified, so no sentence says or implies
    /// it; and nothing here tells a person what to do with the switch.
    @Test func noSentenceSaysWhoPaysOrWhatToDo() {
        let sentences = Self.everySentence()
        #expect(sentences.count > 400, "the grid was built")
        #expect(sentences.contains { $0.contains("ran in fast mode") } && sentences.contains { $0.contains("no published fast-mode price") })
        for sentence in Set(sentences) {
            let lower = sentence.lowercased()
            for word in fastModeBannedWords { #expect(!lower.contains(word), "\"\(word)\" in: \(sentence)") }
            #expect(!lower.contains("recommend") && !lower.contains("consider ") && !lower.contains("you can save"), "advice in: \(sentence)")
        }
    }

    /// The estimate stays an estimate at API rates, and says so wherever it explains a fast request's price.
    @Test func theNoteKeepsItsSourceAndAddsOnlyWhatWasRecorded() {
        let now = Date()
        var s = ActivityFixtures.record("note", agent: .claude, at: now)
        s.costEstimate = 2
        #expect(s.costSourceNote == "estimated at public API rates", "nothing recorded, nothing added")
        s.speedRequests = 40; s.fastRequests = 0; s.priorityRequests = 0; s.batchRequests = 0
        #expect(s.costSourceNote == "estimated at public API rates", "recorded and standard: nothing to add")
        s.fastRequests = 12
        #expect(s.costSourceNote == "estimated at public API rates; 12 requests ran in fast mode, at the fast-mode rate Anthropic publishes for their model")
        s.childCount = 2
        #expect(s.costSourceNote == "estimated at public API rates; a lower bound, because Claude records only a partial output count for spawned runs; "
                + "12 requests ran in fast mode, at the fast-mode rate Anthropic publishes for their model")
        // Under Claude Code's own recorded total the count is given and no rate is claimed for a number that is not Herdway's.
        s.vendorCostUSD = 3
        #expect(s.costSourceNote == "as recorded by Claude for this session, spawned runs included; 12 requests ran in fast mode")
        s.costEstimate = nil; s.fastUnpricedRequests = 2
        #expect(s.costSourceNote == "as recorded by Claude for this session, spawned runs included; 10 requests ran in fast mode; "
                + "2 requests ran in fast mode on a model with no published fast-mode price")
        // Codex's Fast tier keeps its own clause, and gains nothing from Claude Code's fields.
        var codex = ActivityFixtures.record("codex", agent: .codex, at: now)
        codex.costEstimate = 2; codex.fastTierRequests = 312
        #expect(codex.costSourceNote == "estimated at public API rates; 312 requests ran in the Fast tier, at twice the API rate")
    }
}

// MARK: - Renders

/// The inspector's cost note and the Switches row, light and dark, written to `HERDWAY_UI_REVIEW_DIR` when it is set
/// (`TEST_RUNNER_HERDWAY_UI_REVIEW_DIR` under xcodebuild). The words are pinned above; these hold the layout to its width.
@MainActor
@Suite(.sandboxedWrites, .serialized)
struct FastModeRenderTests {
    private static let schemes: [ColorScheme] = [.light, .dark]

    private func session(_ id: String, now: Date) -> SessionRecord {
        var s = ActivityFixtures.record(id, agent: .claude, at: now.addingTimeInterval(-2 * 3_600), minutes: 42, tokens: 1_840_000, project: "/code/atlas-web")
        s.cliVersion = "2.1.294"
        s.models = ["claude-opus-5-5"]
        s.usage = TokenUsage(input: 12_000, output: 96_000, cacheRead: 1_700_000, cacheWrite5m: 32_000)
        s.effortByLevel = ["high": 40]
        s.turns = 40
        s.speedRequests = 40
        s.priorityRequests = 0
        s.batchRequests = 0
        s.endings = []
        return s
    }

    @Test func theCostNoteRendersInItsStates() throws {
        let now = Date()
        var fast = session("fast-priced", now: now)
        fast.fastRequests = 12
        fast.costEstimate = 4.18
        var unpriced = session("fast-unpriced", now: now)
        unpriced.models = ["claude-opus-4-7"]
        unpriced.fastRequests = 3
        unpriced.fastUnpricedRequests = 3
        unpriced.costEstimate = nil
        var recorded = session("fast-recorded-total", now: now)
        recorded.fastRequests = 12
        recorded.costEstimate = 4.18
        recorded.vendorCostUSD = 4.31
        var tiers = session("fast-tiers", now: now)
        tiers.fastRequests = 12; tiers.priorityRequests = 5; tiers.batchRequests = 4; tiers.usInferenceRequests = 6
        tiers.costEstimate = 4.02
        var standard = session("fast-none", now: now)
        standard.fastRequests = 0
        standard.costEstimate = 2.09
        #expect(SessionInspector.costNote(for: fast) == "estimated at public API rates; 12 requests ran in fast mode, at the fast-mode rate Anthropic publishes for their model")
        #expect(SessionInspector.costNote(for: unpriced) == "no estimate: 3 requests ran in fast mode on a model with no published fast-mode price")
        #expect(SessionInspector.costNote(for: standard) == "estimated at public API rates")
        let model = AppModel()
        for (name, s) in [("priced", fast), ("unpriced", unpriced), ("recorded-total", recorded), ("tiers", tiers), ("standard", standard)] {
            for scheme in Self.schemes {
                try renderForReview(SessionInspector(session: s).environmentObject(model).preferredColorScheme(scheme).background(HerdwayTheme.canvas),
                                    size: NSSize(width: 420, height: 1_180), name: "fast-cost-note-\(name)-\(scheme)")
            }
        }
    }

    @Test func theSwitchesRowRenders() throws {
        let now = Date()
        let on = FastModeSwitchTests.config(["fastMode": true])
        let unset = FastModeSwitchTests.config([:])
        let week = [FastModeSwitchTests.session("a", requests: 25, fast: 12, now: now), FastModeSwitchTests.session("b", requests: 15, fast: 0, now: now)]
        let states: [(String, SwitchRecord)] = [
            ("recorded", SwitchInventory.fastModeRow(claude: on, records: week, now: now)),
            ("not-recorded", SwitchInventory.fastModeRow(claude: unset, records: [FastModeSwitchTests.session("s", requests: nil, fast: nil, now: now)], now: now)),
        ]
        #expect(states[0].1.effectiveDisplay == "12 of 40 requests ran in fast mode (sessions of the last 7 days)")
        #expect(states[1].1.effectiveDisplay == "not recorded" && states[1].1.configuredDisplay == "off (default; not set)")
        for (name, row) in states {
            let model = AppModel()
            model.switches = [row]
            for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
            for scheme in Self.schemes {
                try renderForReview(SwitchesView().environmentObject(model).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                    size: NSSize(width: 867, height: 360), name: "fast-switches-\(name)-\(scheme)")
            }
        }
    }
}
