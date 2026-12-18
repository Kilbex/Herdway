import Foundation
import QuotaPierKit

typealias RequestTier = QuotaPierKit.RequestTier

extension QuotaPierKit.RequestTier {
    /// The request's cost at this tier, or nil where no published price covers it.
    func cost(model: String, usage: TokenUsage) -> Double? {
        Pricing.cost(model: model, usage: usage, fast: isFast, batch: isBatch, usInference: isUSInference)
    }
}

/// A session's requests, by what they ran as.
struct RequestTierTally: Sendable, Equatable {
    /// Requests that named a speed, a service tier, an inference geography — the three denominators. A request that
    /// named none is in none of them: "not recorded" and "standard" are different facts.
    var speedRequests = 0
    var tierRequests = 0
    var geoRequests = 0
    var fast = 0
    /// Fast requests that spent tokens on a model the table prices at standard speed and no page prices fast. They are
    /// what makes the session's estimate "n/a", and the count the note gives. A fast request on a model with no row
    /// at all is not here: that session is unpriced for the older reason, and says so.
    var fastUnpriced = 0
    var priority = 0
    var batch = 0
    var usInference = 0

    mutating func count(_ tier: RequestTier, model: String, tokens: Int, priced: Bool) {
        if tier.speed != nil { speedRequests += 1 }
        if tier.serviceTier != nil { tierRequests += 1 }
        if tier.inferenceGeo != nil { geoRequests += 1 }
        if tier.isFast {
            fast += 1
            if !priced, tokens > 0, Pricing.price(for: model) != nil { fastUnpriced += 1 }
        }
        if tier.isPriority { priority += 1 }
        if tier.isBatch { batch += 1 }
        if tier.isUSInference { usInference += 1 }
    }

    /// nil where no request named the key at all, 0 where they named it and none said fast (or priority, or batch).
    func apply(to record: inout SessionRecord) {
        record.speedRequests = speedRequests > 0 ? speedRequests : nil
        record.fastRequests = speedRequests > 0 ? fast : nil
        record.priorityRequests = tierRequests > 0 ? priority : nil
        record.batchRequests = tierRequests > 0 ? batch : nil
        record.fastUnpricedRequests = fastUnpriced > 0 ? fastUnpriced : nil
        record.usInferenceRequests = usInference > 0 ? usInference : nil
    }
}

/// How the requests of the last week ran, for the Switches row: the effective side of `fastMode`.
struct FastModeUsage: Sendable, Equatable {
    /// "This week" (HANDOFF_PLAN §4). A record is in the window by its last activity; its requests are counted whole,
    /// because the index keeps a session's counts and not each request's time — the sentence says "sessions of the
    /// last 7 days" for that reason, and not "requests of the last 7 days".
    static let days = 7
    /// Requests that recorded a speed, and those of them that ran fast.
    var requests = 0
    var fast = 0
    /// Records — sessions and the runs they spawned — that made requests and recorded a speed for none of them.
    var recordsWithoutSpeed = 0

    static func measure(_ records: [SessionRecord], now: Date = Date()) -> FastModeUsage {
        let since = now.addingTimeInterval(-Double(days) * 86_400)
        var out = FastModeUsage()
        for r in records where r.agent == .claude {
            guard let anchor = r.endedAt ?? r.startedAt, anchor >= since, anchor <= now else { continue }
            guard let recorded = r.speedRequests, recorded > 0 else {
                if r.turns > 0, r.usage.total > 0 { out.recordsWithoutSpeed += 1 }
                continue
            }
            out.requests += recorded
            out.fast += min(r.fastRequests ?? 0, recorded)
        }
        return out
    }
}

/// Every sentence T103 puts on screen, built from values (`FastModeTests` holds each to the banned words of L37:
/// nothing here says who pays, and nothing tells anyone what to do with the switch).
enum FastModeCopy {
    // MARK: The cost note

    /// What follows a session's cost note: "; 12 requests ran in fast mode, at the fast-mode rate Anthropic publishes
    /// for their model". Empty for a session whose requests were all standard, and for one that recorded nothing.
    ///
    /// `pricedHere` is false under the agent's own recorded total: that number is Claude Code's, so the counts are
    /// given and no rate is claimed for it.
    static func costClause(_ s: SessionRecord, pricedHere: Bool) -> String {
        var parts: [String] = []
        let unpriced = s.fastUnpricedRequests ?? 0
        if let fast = s.fastRequests, fast - unpriced > 0 {
            parts.append("\(Format.count(fast - unpriced, "request")) ran in fast mode"
                         + (pricedHere ? ", at the fast-mode rate Anthropic publishes for their model" : ""))
        }
        if unpriced > 0, !pricedHere { parts.append(unpricedClause(unpriced)) }
        if let batch = s.batchRequests, batch > 0 {
            parts.append("\(Format.count(batch, "request")) ran in the batch tier" + (pricedHere ? ", at half the API rate" : ""))
        }
        if let us = s.usInferenceRequests, us > 0 {
            parts.append("\(Format.count(us, "request")) ran with US-only inference" + (pricedHere ? ", at 1.1 times the API rate" : ""))
        }
        if let priority = s.priorityRequests, priority > 0 {
            parts.append("\(Format.count(priority, "request")) ran in the Priority Tier"
                         + (pricedHere ? ", which has no published per-token price and is priced here at the standard rate" : ""))
        }
        return parts.map { "; " + $0 }.joined()
    }

    /// "3 requests ran in fast mode on a model with no published fast-mode price".
    private static func unpricedClause(_ n: Int) -> String {
        "\(Format.count(n, "request")) ran in fast mode on a model with no published fast-mode price"
    }

    /// The whole note of a session with no estimate because of fast mode, or nil when that is not why.
    static func unpricedNote(_ s: SessionRecord) -> String? {
        guard let n = s.fastUnpricedRequests, n > 0 else { return nil }
        return "no estimate: " + unpricedClause(n)
    }

    /// The inspector's "Cost (API rates)" value for a session with tokens and no estimate.
    static func unpricedLabel(_ s: SessionRecord) -> String {
        (s.fastUnpricedRequests ?? 0) > 0 ? "n/a (no published fast-mode price)" : "n/a (model not in price table)"
    }

    // MARK: The Switches row

    static let switchTitle = "Fast mode"
    static let switchEffect = "Whether Claude Code asks for faster output from the models that offer it (/fast). Anthropic lists a higher per-token price for a request that runs fast."

    /// What the file says: "on", "off", or nil when neither user file sets the key.
    static func configured(fastMode: Bool?, perSessionOptIn: Bool?) -> String? {
        guard let fastMode else { return nil }
        guard fastMode else { return "off" }
        return perSessionOptIn == true ? "on, and each session starts with it off (fastModePerSessionOptIn)" : "on"
    }

    /// "12 of 40 requests ran in fast mode (sessions of the last 7 days)" — nil when no request in the window
    /// recorded a speed, which the row prints as "not recorded".
    static func effective(_ u: FastModeUsage) -> String? {
        guard u.requests > 0 else { return nil }
        var s = "\(u.fast.formatted()) of \(u.requests.formatted()) \(u.requests == 1 ? "request" : "requests") ran in fast mode (sessions of the last \(FastModeUsage.days) days)"
        if u.recordsWithoutSpeed > 0 {
            s += " · \(Format.count(u.recordsWithoutSpeed, "more session or spawned run", "more sessions or spawned runs")) recorded no speed"
        }
        return s
    }

    static let effectiveSource = "the `speed` Claude Code writes in each request's `usage` once the response has ended, in your sessions and the runs they spawned"

    /// Why there is no reading, when there is none.
    static func effectiveGap(_ u: FastModeUsage) -> String? {
        guard u.requests == 0 else { return nil }
        return u.recordsWithoutSpeed > 0
            ? "\(Format.count(u.recordsWithoutSpeed, "Claude Code session or spawned run", "Claude Code sessions or spawned runs")) of the last \(FastModeUsage.days) days made requests and recorded a speed for none of them."
            : "No Claude Code request in the last \(FastModeUsage.days) days recorded a speed."
    }

    /// Why the row compares nothing, and which files its configured side is. The glyph between the columns keeps the
    /// generic "not directly comparable" sentence every such row has (`InterfaceSweepTests` holds the override to
    /// the one row that checks a bound), so the reason is said here.
    static let switchNote = "The file is the switch as it stands now; the requests are those of the last \(FastModeUsage.days) days, so Herdway shows both and compares neither. /fast writes this key to your user settings; a project's settings file or a managed policy can set it too, and Herdway reads neither for this row."
}

extension SwitchInventory {
    /// Fast mode as configured, beside how the week's requests ran (HANDOFF_PLAN T103).
    ///
    /// The key is `fastMode` in Claude Code's settings schema (2.1.294): "When true, fast mode is enabled. When absent
    /// or false, fast mode is off." — and `fastModePerSessionOptIn`: "When true, fast mode does not persist across
    /// sessions. Each session starts with fast mode off." Claude Code reads both from its merged settings and writes
    /// `fastMode` to the user file itself when `/fast` is used, which is why the two sides are not compared: the
    /// file is the switch as it stands, the records are a week of requests made under whatever it was at the time.
    static func fastModeRow(claude: ClaudeConfig, records: [SessionRecord], now: Date = Date()) -> SwitchRecord {
        let usage = FastModeUsage.measure(records, now: now)
        let effective = FastModeCopy.effective(usage)
        return SwitchRecord(
            agent: .claude, key: "fastMode", title: FastModeCopy.switchTitle, effect: FastModeCopy.switchEffect,
            configured: FastModeCopy.configured(fastMode: claude.userBool("fastMode"), perSessionOptIn: claude.userBool("fastModePerSessionOptIn")),
            configuredDefault: "off", sourceFile: claude.settingFile("fastMode"),
            effective: effective,
            effectiveSource: effective == nil ? nil : FastModeCopy.effectiveSource,
            effectiveGap: FastModeCopy.effectiveGap(usage),
            agreement: .notComparable,
            note: FastModeCopy.switchNote)
    }
}
