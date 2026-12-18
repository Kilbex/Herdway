import Foundation

// The record formats of two agents whose writers Herdway reads without ever having watched them write on most
// testers' Macs: OpenCode and GitHub Copilot CLI. Every rule below names where it was verified — the upstream source at
// a release tag, or for Copilot CLI (closed source) the package it publishes — and, where this Mac holds files the
// writer produced, what those files say. The readers in `SessionIndexer.swift` call into these. Checked 2026-10-02
// against opencode v1.18.34 and Copilot CLI 1.0.91, the latest releases. Antigravity's are in `AntigravityStore.swift`.

// MARK: - OpenCode

/// The `session` row of `~/.local/share/opencode/opencode.db`, as OpenCode writes it.
///
/// Verified at anomalyco/opencode (sst/opencode redirects there) v1.18.34:
/// - `model` is `text({ mode: "json" })` typed `{ id, providerID, variant? }` — JSON text, not a model name
///   (packages/core/src/session/sql.ts). Added with `agent` by migration `20260501142318_next_venus`; first tag
///   v1.14.34 (2026-05-04). Reading it as a string put `{"id":…,"providerID":…}` where the model name belongs.
/// - `cost` and `tokens_*` are the sums of the session's `step-finish` parts (packages/core/src/session/projector.ts,
///   `applyUsage`), backfilled from every assistant message's `data.tokens` by migration
///   `20260510033149_session_usage`; first tag v1.14.49 (2026-05-13).
/// - each part's tokens come from `getUsage` (packages/opencode/src/session/session.ts): `input` is the uncached
///   input (`inputTokens - cacheRead - cacheWrite`), `output` is `outputTokens - reasoningTokens`, and `reasoning`
///   is stored beside it and priced at the output rate.
///
/// Herdway's `output` includes reasoning (`TokenUsage.reasoning` is the part of it that was thinking — see
/// `UsageAvailability` — and Sessions shows it as "N (M thinking)"). So OpenCode's reasoning is added to its
/// output, once; reading `tokens_output` alone dropped every reasoning token from the total.
///
/// The subtraction landed in v1.3.16 (2026-04-06). v1.3.15 and v1.3.0 stored `output: outputTokens` unchanged beside
/// `reasoning` (session/index.ts `getUsage`), so whether an older message's output already held its reasoning
/// depended on what the AI SDK and the provider reported, and the row does not say. The backfill summed messages
/// of every age, so a session first written before v1.3.16 may hold output of either kind, and adding its
/// reasoning could count it twice. Such a row keeps `tokens_output` as recorded and is marked partial rather than
/// given a number nobody recorded. `session.version` is the build that created the session (`InstallationVersion`,
/// packages/core/src/installation/version.ts: the release semver, or `local`).
enum OpenCodeSessionRow {
    /// The model's own id, from the JSON object — or the value as it stands when it is a plain name, which is what
    /// a hand-made or future row might hold.
    static func modelName(_ raw: Any?) -> String? {
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        guard s.hasPrefix("{") else { return s }
        guard let o = JSONC.parse(Data(s.utf8)) as? [String: Any] else { return nil }
        return o.string("id")?.nonEmpty ?? o.string("modelID")?.nonEmpty
    }

    /// True when the build that created the session stored output without reasoning; false when it may not have;
    /// nil when the version says nothing (absent, `local`, or a `0.0.0-…` snapshot), which is read as current.
    static func outputExcludesReasoning(version: String?) -> Bool? {
        guard let v = version else { return nil }
        let numbers = v.split(whereSeparator: { !$0.isNumber }).prefix(3).compactMap { Int($0) }
        guard numbers.count == 3, numbers != [0, 0, 0], v.first?.isNumber == true else { return nil }
        return numbers.lexicographicallyPrecedes([1, 3, 16]) == false
    }

    /// The row's counters as Herdway counts them, and which of them it can vouch for.
    static func usage(input: Int?, output: Int?, reasoning: Int?, cacheRead: Int?, cacheWrite: Int?, version: String?) -> (TokenUsage, UsageAvailability) {
        var observed = Set<UsageAvailability.Counter>()
        if input != nil { observed.insert(.input) }
        if output != nil { observed.insert(.output) }
        if cacheRead != nil { observed.insert(.cacheRead) }
        if cacheWrite != nil { observed.insert(.cacheWrite) }
        if reasoning != nil { observed.insert(.reasoning) }
        var required: Set<UsageAvailability.Counter> = [.input, .output, .cacheRead, .cacheWrite]
        let thinking = TokenUsage.count(reasoning)
        var usage = TokenUsage(input: TokenUsage.count(input), output: TokenUsage.count(output), cacheRead: TokenUsage.count(cacheRead),
                               cacheWrite5m: TokenUsage.count(cacheWrite), cacheWrite1h: 0, reasoning: 0)
        if outputExcludesReasoning(version: version) == false && thinking > 0 {
            // Output of unknown kind: kept as recorded, its reasoning not added, and the total marked partial.
            required.insert(.reasoning)
            observed.remove(.reasoning)
        } else {
            usage.output += thinking
            usage.reasoning = thinking
        }
        return (usage, UsageAvailability(observed: observed, required: required))
    }
}

// MARK: - GitHub Copilot CLI

/// Per-model token counters as Copilot CLI records them.
///
/// Copilot CLI is closed source; these rules come from the package GitHub publishes. `@github/copilot` 1.0.39
/// (installed on this Mac) emits every model call as an `assistant.usage` event with
/// `inputTokens: prompt_tokens`, `outputTokens: completion_tokens`, `cacheReadTokens:
/// prompt_tokens_details.cached_tokens`, `cacheWriteTokens: prompt_tokens_details.cache_creation_tokens` and
/// `reasoningTokens: completion_tokens_details.reasoning_tokens` (app.js), and its bundled changelog says
/// "[1.0.51] Ensure input token usage includes cached" and "[1.0.52] Reasoning tokens display as a parenthetical
/// on output token count". 1.0.91's published schema (schemas/session-events.schema.json) still describes
/// `reasoningTokens` as "Number of output tokens used for reasoning". So the input counter holds the whole prompt
/// and the output counter the whole completion. On this Mac the 11 per-model totals that 1.0.44–1.0.54 wrote all
/// have cache read + cache write ≤ input, and what is left is the uncached tail — 3 tokens for a one-request
/// session, 21,343 of 194.9 M for the largest. Should a row ever say otherwise (cache reads above the input that
/// supposedly holds them), the input is taken as already uncached, the only reading the numbers allow.
struct CopilotModelCounts: Equatable, Sendable {
    var requests = 0
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0
    var reasoning = 0
    /// The required counters every contributing record carried, plus `.reasoning` when one did.
    var observed: Set<UsageAvailability.Counter> = []

    /// Counters already split: `input` is uncached.
    var usage: TokenUsage {
        TokenUsage(input: input, output: output, cacheRead: cacheRead, cacheWrite5m: cacheWrite, cacheWrite1h: 0, reasoning: reasoning)
    }

    /// A `session.shutdown` model entry, `{requests: {count, cost}, usage: {inputTokens, outputTokens,
    /// cacheReadTokens, cacheWriteTokens, reasoningTokens?}}` (schema, 0.0.422 through 1.0.91).
    init(shutdownEntry m: [String: Any]) {
        let u = m.dict("usage") ?? [:]
        requests = TokenUsage.count(m.dict("requests")?.int("count"))
        let prompt = TokenUsage.count(u.int("inputTokens"))
        cacheRead = TokenUsage.count(u.int("cacheReadTokens"))
        cacheWrite = TokenUsage.count(u.int("cacheWriteTokens"))
        input = prompt >= cacheRead + cacheWrite ? prompt - cacheRead - cacheWrite : prompt
        output = TokenUsage.count(u.int("outputTokens"))
        reasoning = TokenUsage.count(u.int("reasoningTokens"))
        if u.int("inputTokens") != nil { observed.insert(.input) }
        if u.int("outputTokens") != nil { observed.insert(.output) }
        if u.int("cacheReadTokens") != nil { observed.insert(.cacheRead) }
        if u.int("cacheWriteTokens") != nil { observed.insert(.cacheWrite) }
        if u.int("reasoningTokens") != nil { observed.insert(.reasoning) }
    }

    init(requests: Int = 0, input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, reasoning: Int = 0,
         observed: Set<UsageAvailability.Counter> = []) {
        self.requests = requests; self.input = input; self.output = output
        self.cacheRead = cacheRead; self.cacheWrite = cacheWrite; self.reasoning = reasoning; self.observed = observed
    }

    static func + (l: CopilotModelCounts, r: CopilotModelCounts) -> CopilotModelCounts {
        CopilotModelCounts(requests: l.requests + r.requests, input: l.input + r.input, output: l.output + r.output,
                           cacheRead: l.cacheRead + r.cacheRead, cacheWrite: l.cacheWrite + r.cacheWrite, reasoning: l.reasoning + r.reasoning,
                           observed: l.observed.intersection(r.observed).union(l.observed.union(r.observed).intersection([.reasoning])))
    }

    /// What `self` adds to `earlier`, never below zero.
    func minus(_ earlier: CopilotModelCounts) -> CopilotModelCounts {
        CopilotModelCounts(requests: max(0, requests - earlier.requests), input: max(0, input - earlier.input), output: max(0, output - earlier.output),
                           cacheRead: max(0, cacheRead - earlier.cacheRead), cacheWrite: max(0, cacheWrite - earlier.cacheWrite),
                           reasoning: max(0, reasoning - earlier.reasoning), observed: observed)
    }
}

/// A Copilot CLI session's event log, `<COPILOT_HOME>/session-state/<id>/events.jsonl` — or the flat
/// `session-state/<id>.jsonl` of older builds, which the CLI itself still reads first when it exists
/// (0.0.422 index.js: `isLegacy` when `<id>.jsonl` exists, else `<id>/events.jsonl`).
///
/// What a log says about tokens, by version:
/// - `assistant.usage` — the per-call event — is ephemeral and never written to the log (schema: `"ephemeral":
///   true`; none in this Mac's 12 logs). From 0.0.422 the session's totals are written once per run instead, as
///   the `modelMetrics` of a `session.shutdown` event ("[0.0.422] Session usage metrics (requests, tokens, code
///   changes) are now persisted to events.jsonl after each session ends", in the changelog 1.0.91 bundles). A
///   run that ends without one — still open, killed, crashed — leaves its tokens in no shutdown event.
/// - Up to 1.0.65 the session's usage tracker starts each run at zero and is rebuilt on resume by replaying the
///   log (`fromEvents`), which restores nothing, since no persisted event carries tokens (app.js of 1.0.39 and of
///   every release from 1.0.54 to 1.0.65): every shutdown holds its own run only. From 1.0.66 the replay restores
///   the last shutdown's totals first (`processShutdown`, app.js of 1.0.66 through 1.0.70; 1.0.91 keeps a
///   `session.usage_checkpoint` "for reconstructing aggregate accounting on resume"), so a later shutdown holds
///   every earlier run as well. A resume event does not say which build resumed, so each later shutdown is
///   compared with what its own run's messages produced; see `CopilotUsage.fromLog`.
/// - `assistant.message` carries the call's `outputTokens` ("Actual output token count from the API response
///   (completion_tokens)", schema from 0.0.422 — the build that began writing shutdown totals — through 1.0.91) and
///   its `model`. On this Mac the messages of each of 11 sessions add up to exactly the output of its shutdown
///   event, one message per request.
/// - Compaction calls are kept out of the per-model token counters in every build read (1.0.39 ignores them;
///   1.0.54–1.0.67 add only their AI-unit cost); their own record, `session.compaction_complete`, may hold an
///   estimated input count (`inputTokens || estimatedInputTokens`, 1.0.39), so Herdway does not add it either.
///   That leaves 22 compactions on this Mac in no total, as Copilot's own `/usage` leaves them — 1.1 % of input
///   and 9.9 % of output in the session that had most of them (14).
struct CopilotEventLog: Sendable {
    struct Run: Sendable {
        /// The `modelMetrics` of the `session.shutdown` that closed this run; nil when nothing closed it.
        var shutdown: [String: CopilotModelCounts]?
        var shutdownAt: Date?
        var messages = 0
        /// Messages that carried `outputTokens`, and what they add up to.
        var messagesWithOutput = 0
        var messageOutput = 0
        /// Messages and their output by the model that produced them; `unknown` when a message names none.
        var messageModels: [String: Int] = [:]
        var messageOutputByModel: [String: Int] = [:]
    }
    var runs: [Run] = []
    /// `session.start`'s `copilotVersion`: the build that created the session.
    var copilotVersion: String?

    /// The log at `url`, or nil when it could not be opened.
    static func read(_ url: URL) -> CopilotEventLog? {
        var log = CopilotEventLog()
        var current: Run? = nil
        let complete = JSONL.forEachLine(at: url) { line in
            // Most lines are tool traffic. Only four event types say anything about tokens, and a byte scan for
            // their names costs nothing next to parsing every line; the parse below then checks the top-level
            // `type`, so a name quoted inside some other event changes nothing.
            guard JSONL.contains(line, "assistant.message") || JSONL.contains(line, "session.start")
                    || JSONL.contains(line, "session.resume") || JSONL.contains(line, "session.shutdown"),
                  let e = JSONL.object(line), let type = e.string("type") else { return true }
            let data = e.dict("data") ?? [:]
            switch type {
            case "session.start", "session.resume":
                if let open = current { log.runs.append(open) }
                current = Run()
                if type == "session.start", log.copilotVersion == nil { log.copilotVersion = data.string("copilotVersion") }
            case "session.shutdown":
                var run = current ?? Run()
                var metrics: [String: CopilotModelCounts] = [:]
                for (model, entry) in data.dict("modelMetrics") ?? [:] {
                    if let entry = entry as? [String: Any] { metrics[model] = CopilotModelCounts(shutdownEntry: entry) }
                }
                run.shutdown = metrics
                run.shutdownAt = CopilotSessions.parseDate(e.string("timestamp"))
                log.runs.append(run)
                current = nil
            case "assistant.message":
                var run = current ?? Run()
                let model = data.string("model") ?? "unknown"
                run.messages += 1
                run.messageModels[model, default: 0] += 1
                if let out = data.int("outputTokens") {
                    run.messagesWithOutput += 1
                    run.messageOutput += TokenUsage.count(out)
                    run.messageOutputByModel[model, default: 0] += TokenUsage.count(out)
                }
                current = run
            default: break
            }
            return true
        }
        if let open = current { log.runs.append(open) }
        // A failed read can stop after a shutdown from an earlier run. Returning that prefix as a complete
        // log silently loses the later run's usage and lets the memo retain it under the unchanged file stamp.
        guard complete else { return nil }
        return log
    }

    /// `session-state/<id>.jsonl` when it exists, else `session-state/<id>/events.jsonl`.
    static func url(stateRoot: URL, sessionId: String) -> URL? {
        let flat = stateRoot.appending(path: "\(sessionId).jsonl")
        if FS.exists(flat) { return flat }
        let nested = stateRoot.appending(path: sessionId).appending(path: "events.jsonl")
        return FS.exists(nested) ? nested : nil
    }
}

/// Logs already read, by path and size/modification time. Copilot sessions are rebuilt from the database on every
/// pass, and a log that has not changed says the same thing it said last time; this Mac's largest is 21.6 MB.
final class CopilotEventLogMemo: @unchecked Sendable {
    static let shared = CopilotEventLogMemo()
    private let lock = NSLock()
    private var entries: [String: (fingerprint: String, log: CopilotEventLog)] = [:]

    func log(at url: URL) -> CopilotEventLog? {
        let fingerprint = SessionIndexer.fingerprint(url)
        lock.lock()
        if let hit = entries[url.path], hit.fingerprint == fingerprint { lock.unlock(); return hit.log }
        lock.unlock()
        guard let log = CopilotEventLog.read(url) else { return nil }
        // A concurrent append must be retried next time even if the reader reached EOF.
        guard SessionIndexer.fingerprint(url) == fingerprint else { return log }
        lock.lock()
        if entries.count > 4_096 { entries.removeAll(keepingCapacity: true) }
        entries[url.path] = (fingerprint, log)
        lock.unlock()
        return log
    }
}

/// A Copilot session's tokens, from whichever records hold them.
///
/// From 1.0.69 (absent from 1.0.68) Copilot CLI writes one row per model call into `assistant_usage_events` in
/// the same `session-store.db` Herdway lists sessions from — `input_tokens`, `output_tokens`, `cache_read_tokens`,
/// `cache_write_tokens`, `reasoning_tokens` and the rest, inserted with the `assistant.usage` event's fields
/// (1.0.91 runtime.node: `CREATE TABLE IF NOT EXISTS assistant_usage_events`, `INSERT INTO assistant_usage_events`;
/// its own tool documentation calls them "exact local model usage for sessions recorded after usage persistence
/// was introduced"). Those rows cover every call, an open or crashed run included, and summing them cannot count
/// a resumed run twice, so they are preferred. Older sessions have only their log; a session begun before 1.0.69
/// and resumed after has both, and its runs that ended before the first row are taken from the log.
struct CopilotUsage: Sendable {
    var byModel: [String: CopilotModelCounts] = [:]
    /// Counters every contributing record carried; nil while nothing has contributed.
    var observed: Set<UsageAvailability.Counter>?
    /// A run spent tokens that no record holds: it called a model and ended without a shutdown event, before
    /// usage rows existed.
    var lost = false

    var usage: TokenUsage { byModel.values.reduce(TokenUsage()) { $0 + $1.usage } }

    var availability: UsageAvailability {
        guard let observed else { return lost ? UsageAvailability(observed: [], required: [.input, .output]) : .absent }
        // `.total` stands for "the session's whole total". It is never observed, so requiring it marks a session
        // that lost a run as partial without calling the counters it did record "not recorded".
        let required: Set<UsageAvailability.Counter> = lost ? [.input, .output, .cacheRead, .cacheWrite, .total] : [.input, .output, .cacheRead, .cacheWrite]
        return UsageAvailability(observed: observed, required: required)
    }

    /// Requests by model, for ranking. A message that named no model is counted in the tokens, under `unknown`,
    /// which leaves the session unpriced, and is not offered as a model's name.
    var requestsByModel: [String: Int] { byModel.mapValues(\.requests).filter { $0.value > 0 && $0.key != "unknown" } }

    mutating func add(model: String, _ counts: CopilotModelCounts) {
        byModel[model] = byModel[model].map { $0 + counts } ?? counts
        let required = counts.observed.intersection([.input, .output, .cacheRead, .cacheWrite])
        let reasoning = counts.observed.intersection([.reasoning])
        observed = observed.map { $0.intersection(required).union($0.intersection([.reasoning])).union(reasoning) } ?? required.union(reasoning)
    }

    /// Output-only: a run that ended without a shutdown event, read from its messages' `outputTokens`.
    mutating func addMessagesOnly(_ run: CopilotEventLog.Run) {
        guard run.messages > 0 else { return }
        guard run.messagesWithOutput == run.messages else { lost = true; return }
        for (model, requests) in run.messageModels {
            let counts = CopilotModelCounts(requests: requests, output: run.messageOutputByModel[model] ?? 0, observed: [.output])
            byModel[model] = byModel[model].map { $0 + counts } ?? counts
        }
        observed = observed.map { $0.intersection([.output, .reasoning]) } ?? [.output]
    }

    /// The session's own spend from its event log, run by run.
    ///
    /// A run closed by a shutdown contributes that shutdown's totals — less the previous shutdown's when they
    /// already include it. Whether they do is decided by the run's own messages: a per-run total is close to what
    /// they add up to, a cumulative one close to that plus the previous total. Output is compared where every
    /// message carried it (an exact match on this Mac), the request count otherwise.
    static func fromLog(_ log: CopilotEventLog, endingBefore limit: Date? = nil) -> CopilotUsage {
        var runs = log.runs
        if let limit {
            // Rows cover the first run that did not end before them and every run after it. A run with no
            // shutdown of its own is placed by the runs around it.
            guard let last = runs.lastIndex(where: { $0.shutdownAt.map { $0 < limit } ?? false }) else { return CopilotUsage() }
            runs = Array(runs[...last])
        }
        var out = CopilotUsage()
        var previous: [String: CopilotModelCounts]? = nil
        for run in runs {
            guard let shutdown = run.shutdown else {
                out.addMessagesOnly(run)
                continue
            }
            var own = shutdown
            if let prior = previous, includesPrevious(shutdown, previous: prior, run: run) {
                for (model, counts) in shutdown { own[model] = prior[model].map { counts.minus($0) } ?? counts }
            }
            let spent = own.filter { $0.value.requests > 0 || $0.value.usage.total > 0 }
            for (model, counts) in spent { out.add(model: model, counts) }
            // A shutdown whose run called no model is still a record of that run: zero, measured.
            if spent.isEmpty { out.observed = out.observed ?? [.input, .output, .cacheRead, .cacheWrite] }
            previous = shutdown
        }
        return out
    }

    /// Whether `shutdown`'s totals already hold `previous`'s.
    static func includesPrevious(_ shutdown: [String: CopilotModelCounts], previous: [String: CopilotModelCounts], run: CopilotEventLog.Run) -> Bool {
        let total = shutdown.values.reduce(CopilotModelCounts()) { $0 + $1 }
        let prior = previous.values.reduce(CopilotModelCounts()) { $0 + $1 }
        // A cumulative total can never be smaller than the one before it, for any model.
        for (model, p) in previous {
            guard let s = shutdown[model], s.requests >= p.requests, s.output >= p.output, s.input >= p.input else { return false }
        }
        if run.messages > 0, run.messagesWithOutput == run.messages {
            return abs(total.output - (prior.output + run.messageOutput)) < abs(total.output - run.messageOutput)
        }
        return abs(total.requests - (prior.requests + run.messages)) < abs(total.requests - run.messages)
    }

    /// Rows from `assistant_usage_events`, already summed per model by the query in `CopilotSessions`.
    static func fromRows(_ rows: [String: CopilotModelCounts]) -> CopilotUsage {
        var out = CopilotUsage()
        for (model, counts) in rows { out.add(model: model, counts) }
        return out
    }

    /// Rows where there are any, plus the log's runs that ended before the first of them; the log alone otherwise.
    static func combine(rows: [String: CopilotModelCounts]?, firstRowAt: Date?, log: CopilotEventLog?) -> CopilotUsage {
        if let rows, !rows.isEmpty {
            var out = fromRows(rows)
            if let log, let firstRowAt {
                let earlier = fromLog(log, endingBefore: firstRowAt)
                for (model, counts) in earlier.byModel { out.add(model: model, counts) }
                if earlier.lost { out.lost = true }
            }
            return out
        }
        return log.map { fromLog($0) } ?? CopilotUsage()
    }
}
