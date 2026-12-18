import Foundation

// The per-request split of a session's context.
//
// The height of a bar is the vendor's own counter; the parts are what arrived since the previous request.
// The original reference over this Mac's 321 top-level Claude sessions used Herdway's
// `ToolTokenCalibration` from `sessions-v12.json` and Herdway's own `TokenEstimator`; the parts summed to the
// measured growth within ±10 % on 85.0 % of sessions (±5 % on 61.4 %, ±15 % on 93.1 %), median session ratio
// 1.015, 113,238,091 attributed against 111,552,923 measured. Per request, of the 30,015 pairs that grow by
// at least 1,000 tokens, 67.5 % land within ±10 % and the median error is 4.1 %; the 19,513 pairs below that
// are dominated by the 30-token framing constant. A 2026-09-24 isolated run over the larger current corpus
// measured 292/462 (63.2 %) within ±10 %: 15/134 skill benchmarks and 277/328 other sessions. The 80 %
// acceptance gate is open (Q36). The residual is carried as `unattributed` rather than
// folded into whichever part is nearest.
//
// Nothing here is indexed: only `SessionRecord.fileReads` is, because it answers a cross-session question. A
// timeline someone has opened is kept instead, by `TimelineStore` in memory and by `TimelineCache` on disk,
// so it reopens without its transcript being read again (T79). Measured with -O on the synthetic corpus
// (`tools/timeline_corpus.py`, Apple M5, 2026-10-02): the 70.7 MB transcript built in 5.0–5.6 s, 93 % of it
// in the record logic of `ClaudeTranscripts.parse`'s walk — ISO-8601 dates about half, `String.count` on
// bridged tool results about a third — with 6 % in JSONSerialization and under 0.1 % in `assemble`; its 9,090
// points and 35,190 parts encode to 4.63 MB of JSON, which reads and decodes in 55–65 ms.

/// One request's place in a session's context, and what put it there.
struct RequestPoint: Identifiable, Sendable, Hashable, Codable {
    var id: Int { index }
    /// Position in the session, 1-based. The x value of the bar.
    var index: Int
    /// The request id the agent stamped, for the hover and for a fixture to pin.
    var requestKey: String
    var at: Date? = nil
    /// The context this request was sent with, from the vendor's counter. The bar's true height.
    var context: Int
    /// This request's own output, from the vendor's counter. Becomes the next request's written tokens.
    var outputTokens: Int = 0
    /// `output_tokens_details.thinking_tokens`, nil where the build did not write one.
    var thinkingTokens: Int? = nil
    var model: String? = nil
    /// The level this request ran at (`effort`), when it carried one.
    var effort: String? = nil
    /// What arrived between the previous request and this one, largest first.
    var parts: [RequestPart] = []
    /// measured growth − Σ parts. Positive: content Herdway could not name. Negative: the calibrated ratio
    /// over-charged this gap. Zero on the first request, whose bar is the baseline.
    var unattributed: Int = 0
    /// Names recorded by a deferred-tools delta in this request's gap about which Claude Code recorded nothing
    /// further, set only when the growth was not fully explained. For these the transcript does not say
    /// whether each name was only announced or whether its definition entered this request's context. A delta
    /// its own `deferred_tools_record` marks as a name-only announcement is left out — no definition was sent
    /// for it — and one whose names that record lists as sent moves to `unsizedDefinitionNames`.
    var surfacedToolNames: [String] = []
    /// Tools whose definitions entered context in this gap — loaded by a ToolSearch result, or surfaced by a
    /// delta Claude Code recorded as sent — but which have too few measured loads to size
    /// (`ToolTokenCalibration.minimumDefinitionLoads`). Set only when the growth was not fully explained.
    var unsizedDefinitionNames: [String] = []
    /// Set on the first request of a session, or the first after a gap.
    var isBaseline: Bool = false
}

/// One named contributor to one request's growth.
struct RequestPart: Sendable, Hashable, Codable {
    enum Kind: String, Sendable, CaseIterable, Codable {
        /// The context the session opened with: system prompt, instruction files, tool schemas, skill listing.
        case baseline
        /// `output_tokens` minus `thinking_tokens`, split below into text and tool_use by character share.
        case said                   // assistant text blocks
        case wrote                  // tool_use inputs
        /// `thinking_tokens`, where the build wrote one.
        case reasoning
        /// `thinking` present in the transcript but not counted — 2.1.224 and 2.1.227.
        case reasoningNotCounted
        case toolResult
        /// Tool definitions a ToolSearch result loaded by `tool_reference`, at each tool's median measured load
        /// in the user's own transcripts (`ToolTokenCalibration.definitionTokens`). Calibrated, not read: the
        /// transcript names the tool, and the cost is what loading it has measured before.
        case toolDefinitions
        case image
        case prompt
        case injected               // isMeta user text, `<tag>`-prefixed user text, `attachment`, `system`
        case unattributed

        /// The word the chart's legend and the hover use. Kept beside the case so two surfaces drawing the
        /// same split cannot name a band differently.
        var label: String {
            switch self {
            case .baseline: "session baseline"
            case .said: "said"
            case .wrote: "wrote"
            case .reasoning: "reasoning"
            case .reasoningNotCounted: "reasoning, not counted"
            case .toolResult: "tool results"
            case .toolDefinitions: "tool definitions (calibrated)"
            case .image: "images"
            case .prompt: "your prompt"
            case .injected: "injected"
            case .unattributed: "unattributed"
            }
        }
    }
    var kind: Kind
    var tokens: Int
    /// "Bash", "Read", "skill_listing", … — the tool or the attachment type. Empty for `said`/`wrote`/`baseline`.
    var label: String = ""
    /// The file the model named in `input.file_path`, when it named one. Drives Reveal and the table link.
    var path: String? = nil
}

/// A break in the series: a compaction, or a context reset the user caused.
struct TimelineGap: Sendable, Hashable, Codable {
    enum Cause: Sendable, Hashable, Codable {
        /// `system`/`compact_boundary`, with `compactMetadata`. The only case that may say "compacted".
        case compaction(trigger: String, preTokens: Int, postTokens: Int, droppedTokens: Int)
        /// A `<command-name>` in the gap — `/model` and `/effort` reset the cached prefix. 7 of this Mac's
        /// 13 Claude drops are these.
        case command(String)
        /// A drop with neither marker. 4 of the 13. Named, never explained.
        case unexplained
    }
    /// The index of the request the gap sits before.
    var beforeIndex: Int
    var cause: Cause
    var from: Int
    var to: Int
}

/// A session's whole shape, and how much of it Herdway could read.
struct SessionTimeline: Sendable, Hashable, Codable {
    var recordID: String            // SessionRecord.id
    var agent: AgentKind
    var points: [RequestPoint] = []
    var gaps: [TimelineGap] = []
    var contextWindow: Int? = nil
    /// Σ measured growth over non-gap pairs, and Σ attributed. The header states the agreement. The
    /// attributed total excludes the `unattributed` filler, which is the residual itself.
    var measuredGrowth: Int = 0
    var attributedGrowth: Int = 0
    /// False when the transcript was read from the tail only (Codex over the size cap) or is no longer on disk.
    var isComplete: Bool = true
    /// Why it is not complete, for the sentence the pane prints instead of a claim.
    var truncationReason: String? = nil
    /// Codex writes one cumulative counter per turn and no per-request parts, so its bars have a height and
    /// no split. The pane says so rather than drawing an empty stack.
    var hasParts: Bool = true
    /// Deferred tool names recorded in gaps with positive unexplained growth. A name alone does not establish
    /// that a definition entered context; the vendor also uses name-only announcements in this record type,
    /// and the names of a delta its own `deferred_tools_record` marks as one are not counted here.
    var deferredToolNameMentions = 0
    /// True when a read stopped before the end of what it set out to read: a failed open, a read error, a
    /// deadline. Such a timeline describes one attempt rather than the file — a retry can read further while
    /// the file stays exactly as it was — so `TimelineCache` never keeps one. A rollout read from its tail on
    /// purpose is not this: the same bytes give the same tail.
    var readStoppedEarly = false

    // Comparing endpoints directly keeps exactly 110 / 100 inside the inclusive upper bound.
    static let agreementBand = 0.90...1.10

    var agreement: Double? {
        guard measuredGrowth > 0 else { return nil }
        return Double(attributedGrowth) / Double(measuredGrowth)
    }
}

// MARK: - Building one

/// The split, as a free function on an enum.
///
/// Never a `static func` on a `View`: such a function inherits `@MainActor` and a test that calls it off the
/// main queue traps in `dispatch_assert_queue`, which is what `SessionsView.effortHelp` records.
enum RequestTimeline {
    /// Above this many bytes a rollout is read from its tail instead of scanned whole. The same cap
    /// `CodexSessions.record(for:)` already uses. 12 of this Mac's 2,275 rollouts are above it; the largest is
    /// 413.1 MB, and a substring-prefiltered pass over its 5,532 counter lines costs 319 ms in the reference,
    /// against the 200 ms a selection has.
    static let fullScanBytes = 60_000_000
    /// What is read instead. A Codex counter is cumulative, so the last 8 MB still yields a true shape for
    /// the end of the thread — it just does not begin where the thread did, which is what `isComplete` says.
    static let tailScanBytes = 8 << 20

    /// Written into every cached timeline's key beside the build fingerprint (`TimelineCacheKey`).
    ///
    /// The fingerprint already changes with every build whose bytes differ, so a rule changed here can never be
    /// served from a cache the old rule wrote — that is `SessionIndexer.adoptableCache`'s lesson, and the reason
    /// this number is not the defence. It is the statement a person makes on purpose: bump it when the split's
    /// rules or `SessionTimeline`'s shape change, so the entry says which parser it describes even where two
    /// builds could share a fingerprint (an unsigned copy falls back to the executable's size and date).
    /// 3: Codex compaction markers, which carry their total on unchanged, are no longer folded away as repeats.
    static let parserVersion = 4

    /// What the Sessions pane draws for a record: the Claude split, the Codex turns, or an empty timeline for an
    /// agent whose sessions are not a file this can walk.
    ///
    /// One function, so `TimelineStore` and a fixture that compares a cached timeline with a fresh one build it
    /// the same way. It is the switch the pane used to hold inside its detached task, unchanged.
    static func build(for record: SessionRecord, calibration: ToolTokenCalibration) -> SessionTimeline {
        let path = record.transcriptPath
        // OpenCode and Copilot keep their sessions in a database, not a file this can walk.
        guard !path.hasPrefix("db:") else { return SessionTimeline(recordID: record.id, agent: record.agent) }
        let url = URL(fileURLWithPath: path)
        switch record.agent {
        case .claude: return build(transcript: url, record: record, calibration: calibration)
        case .antigravity: return AntigravityDiagnostics.timeline(url, record: record)
        case .codex: return buildCodex(rollout: url, record: record)
        default: return SessionTimeline(recordID: record.id, agent: record.agent)
        }
    }

    /// The Claude split: one bar per billed request, from the transcript and the vendor's own counters.
    ///
    /// The whole file is read whatever its size. A tail is not an option here the way it is for Codex:
    /// requests are grouped by `requestId` across the whole file (`ClaudeTranscripts.RequestUsage`), so a
    /// tail would split one request into several reporting the same context and would take a mid-session
    /// context for the session's baseline. The current local corpus includes a 79 MB transcript, above the
    /// measured <=1 MB fast-path contract; large files stay available with a visible loading state.
    static func build(transcript: URL, record: SessionRecord, calibration: ToolTokenCalibration) -> SessionTimeline {
        build(transcript: transcript, record: record, collector: TimelineCollector(calibration: calibration))
    }

    /// The Q36 probe inspects the same parsed evidence that produced the displayed timeline.
    static func build(transcript: URL, record: SessionRecord, collector: TimelineCollector) -> SessionTimeline {
        var timeline = SessionTimeline(recordID: record.id, agent: record.agent, contextWindow: record.contextWindow)
        guard FS.exists(transcript) else {
            // Claude Code deletes transcripts after `cleanupPeriodDays`. 0 of this Mac's 1,733 Claude records
            // point at a missing file today, and the retention makes it a certainty later. The number of days
            // is not read here: it is a settings file, this runs on every selection, and the pane already has
            // the answer in `SessionCoverage.retentionDays`.
            timeline.isComplete = false
            timeline.truncationReason = "this transcript is no longer on disk"
            return timeline
        }
        // A child's sidecar names the call that spawned a fork. The index supplies this context so the
        // parser omits the copied prefix; the timeline must make the same walk. Nested children name their
        // immediate spawner as the parent, while their own id still begins with the session directory's id.
        let child: ClaudeTranscripts.ChildContext? = record.parentSessionId.map { parent in
            let suffix = ":" + transcript.deletingPathExtension().lastPathComponent
            let session = record.sessionId.hasSuffix(suffix) ? String(record.sessionId.dropLast(suffix.count)) : parent
            return ClaudeTranscripts.ChildContext(parentSessionId: session, workflowRunId: record.workflowRunId)
        }
        if ClaudeTranscripts.parse(transcript, child: child, timeline: collector)?.transcriptFullyParsed != true {
            timeline.isComplete = false
            timeline.truncationReason = "transcript read stopped before its end"
            timeline.readStoppedEarly = true
        }
        return assemble(collector, into: timeline)
    }

    /// Pass 2: one bar per request, and the gap walk.
    ///
    /// Its own cursor, deliberately. The calibration in `ClaudeTranscripts.parse` advances a cursor
    /// monotonically over the same records for a different question; a second consumer that shared and
    /// rewound it would mis-attribute every later pair.
    private static func assemble(_ collector: TimelineCollector, into base: SessionTimeline) -> SessionTimeline {
        var timeline = base
        let ordered = collector.orderedRequests()
        guard let first = ordered.first else { return timeline }

        // The first bar is not decomposed. What loads before request 1 — system prompt, instruction files,
        // tool schemas, skill listing — is the Projects view's question and `ContextForecaster`'s answer;
        // splitting it here would be a second, unmeasured account of the same thing.
        timeline.points.append(RequestPoint(index: 1, requestKey: first.key, at: first.at, context: first.context,
                                            outputTokens: first.output, thinkingTokens: first.thinking,
                                            model: first.model, effort: first.effort,
                                            parts: [RequestPart(kind: .baseline, tokens: first.context)],
                                            unattributed: 0, isBaseline: true))
        guard ordered.count > 1 else { return timeline }

        let items = collector.items.sorted { $0.index < $1.index }
        var cursor = 0
        for i in 1..<ordered.count {
            let previous = ordered[i - 1], next = ordered[i]
            // From the previous request's FIRST record, not its last: a request's own agentic loop consumes
            // its tool results inside its span, and the growth they caused lands in this delta. The same rule
            // the calibration uses, for the same reason.
            while cursor < items.count, items[cursor].index <= previous.firstRecord { cursor += 1 }
            var scan = cursor
            var inGap: [TimelineCollector.Item] = []
            while scan < items.count, items[scan].index < next.firstRecord { inGap.append(items[scan]); scan += 1 }

            let growth = next.context - previous.context
            let compaction = inGap.compactMap(\.compaction).first
            if growth < 0 || compaction != nil {
                let cause: TimelineGap.Cause = compaction
                    ?? inGap.compactMap(\.command).first.map { TimelineGap.Cause.command($0) }
                    ?? .unexplained
                timeline.gaps.append(TimelineGap(beforeIndex: i + 1, cause: cause, from: previous.context, to: next.context))
                // A drop is a marked band, never a bar, and it is not counted in the agreement: nothing
                // Herdway can read explains where a dropped prefix went.
                timeline.points.append(RequestPoint(index: i + 1, requestKey: next.key, at: next.at, context: next.context,
                                                    outputTokens: next.output, thinkingTokens: next.thinking,
                                                    model: next.model, effort: next.effort,
                                                    parts: [RequestPart(kind: .baseline, tokens: next.context)],
                                                    unattributed: 0, isBaseline: true))
                continue
            }

            var parts: [RequestPart] = []
            var surfacedInGap: [String] = []
            var unsizedInGap: [String] = []
            if let thinking = previous.thinking {
                parts.append(RequestPart(kind: .reasoning, tokens: thinking))
            } else if !collector.sawThinkingCounter {
                // A zero-token part with a label, never a guess. 0 of this Mac's 1,925 requests on 2.1.224 and
                // 0 of its 12,537 on 2.1.227 carry the counter, and 2.1.235 and later carry it on all but 11
                // of 35,400. Subtracting an assumed share of output instead was measured and is wrong:
                // reasoning is carried forward in full, and removing it dropped the original 321-session
                // reference's ±10 % band from 85.0 % to 44.9 % and its ratio from 1.015 to 0.874.
                parts.append(RequestPart(kind: .reasoningNotCounted, tokens: 0, label: "not counted before 2.1.235"))
            }
            // The vendor's total, split for display only by the character share the two block kinds had. The
            // sum is exact; the split is proportional, and the hover says so.
            let written = max(0, previous.output - (previous.thinking ?? 0))
            let denominator = max(1, previous.textChars + previous.toolUseChars)
            let said = Int((Double(written) * Double(previous.textChars) / Double(denominator)).rounded())
            parts.append(RequestPart(kind: .said, tokens: said))
            parts.append(RequestPart(kind: .wrote, tokens: written - said))
            for item in inGap {
                parts.append(contentsOf: item.parts)
                unsizedInGap.append(contentsOf: item.unsizedDefinitionNames)
                guard !item.surfacedToolNames.isEmpty else { continue }
                // Decided here, once the whole transcript has been read, because Claude Code writes its record
                // of a delta after the request that carried it. A name-only announcement had no definition
                // sent with it: the 2.1.280 request builder renders such a delta with no surfaced names and
                // adds no `tool_addition`. The 139 of them in this Mac's measured gaps on 2026-09-24 with no
                // ToolSearch load beside them left a median 217 tokens unexplained (p10 199, p90 241) with no
                // skill launch in the same gap and 824 (p10 810, p90 974) with one — what varied was the text
                // beside the names, not the names.
                switch collector.announcement(of: item) {
                case .nameOnly: continue
                case .sent: unsizedInGap.append(contentsOf: item.surfacedToolNames)
                case .unrecorded: surfacedInGap.append(contentsOf: item.surfacedToolNames)
                }
            }

            // A zero-token band is nothing to look at and nothing to hover. The one exception is the part
            // whose whole content is its label.
            parts.removeAll { $0.tokens <= 0 && $0.kind != .reasoningNotCounted }
            let attributed = parts.reduce(0) { $0 + $1.tokens }
            let residual = growth - attributed
            if residual > 0 {
                timeline.deferredToolNameMentions += surfacedInGap.count
                parts.append(RequestPart(kind: .unattributed, tokens: residual))
            }
            // A negative residual is never drawn as a band — there is no honest stacked representation of one.
            // It is carried on the point and named in the hover. 30 of this Mac's 321 sessions over-attribute
            // by more than 10 % and 18 under-attribute by more than 10 %; the over-attributed ones are Bash
            // sessions whose 10–25 KB results run nearer 2.5 characters per token than the 2.02 the flat Bash
            // ratio charges, which is the calibration's own ±15 %.
            parts.sort { $0.tokens > $1.tokens }
            timeline.points.append(RequestPoint(index: i + 1, requestKey: next.key, at: next.at, context: next.context,
                                                outputTokens: next.output, thinkingTokens: next.thinking,
                                                model: next.model, effort: next.effort,
                                                parts: parts, unattributed: residual,
                                                surfacedToolNames: residual > 0 ? surfacedInGap : [],
                                                unsizedDefinitionNames: residual > 0 ? unsizedInGap : [], isBaseline: false))
            timeline.measuredGrowth += growth
            timeline.attributedGrowth += attributed
        }
        return timeline
    }

    /// The Codex half: one bar per turn, from the thread's own cumulative counter.
    ///
    /// `fullScanBytes` is a parameter so a fixture can drive the tail path without a 60 MB file.
    static func buildCodex(rollout: URL, record: SessionRecord, fullScanBytes: Int = RequestTimeline.fullScanBytes) -> SessionTimeline {
        // Codex writes one cumulative counter per turn and nothing that says what moved it, so there are no
        // parts to draw. The pane says so rather than drawing an empty stack.
        var timeline = SessionTimeline(recordID: record.id, agent: record.agent, contextWindow: record.contextWindow, hasParts: false)
        guard FS.exists(rollout) else {
            timeline.isComplete = false
            timeline.truncationReason = "this rollout is no longer on disk"
            return timeline
        }
        // What a read of it yields — for a compressed rollout its content, as the index's own 60 MB rule reads it
        // (`CodexSessions.contentBytes`). By its bytes on disk, a rollout of 180 MB compressed under 60 MB was read
        // whole, and a larger one was "the last 8 MB of a 61 MB rollout".
        let size = CodexSessions.contentBytes(rollout)
        var previous: Int? = nil
        // The last counted event's cumulative `total_token_usage`, as five numbers. A rate-limit refresh can send
        // the previous `info` again unchanged, and an event that spent nothing since the last one is not a turn.
        var lastCumulative: [Int]? = nil
        // A spawned child or a fork opens with the history it replayed, counters included — 82 of them, climbing
        // to 214,916 tokens, ahead of one child's own turns here. Those are the parent's turns, not this thread's.
        // Known only when the file is read from its head; a tail read starts past them anyway.
        var replayedLeft = size > Int64(fullScanBytes) ? 0 : CodexSessions.replayedCounterCount(rollout: rollout)

        func consume(_ line: Data) {
            guard JSONL.contains(line, "\"token_count\"") else { return }
            guard let d = JSONL.object(line), let payload = d["payload"] as? [String: Any],
                  payload.string("type") == "token_count" else { return }
            // A rate-limit refresh is also a `token_count` and carries `info: null` — 16 of the 56,974 events
            // in the 400 newest rollouts here. It is not a turn and must not displace the last real counter.
            guard let info = payload["info"] as? [String: Any] else { return }
            if let window = info.int("model_context_window"), window > 0 { timeline.contextWindow = window }
            // Counted as `replayBaseline` counts them: every counter that carries a cumulative total.
            if replayedLeft > 0, info["total_token_usage"] is [String: Any] { replayedLeft -= 1; return }
            guard let reading = CodexSessions.contextReading(fromInfo: info) else { return }
            // After the replay count above, which counts every counter the parent's history carried, repeats
            // included. Each repeat used to become a turn of its own — the same context drawn again as a flat
            // bar, and a header that read "53 turns" for a thread with 36 counters that moved.
            //
            // A repeat is the same counter twice, the last turn's usage with the total. A compaction marker carries the
            // total on unchanged (`RecordedOutcomes.noteCodexCompaction`) beside a `last_token_usage` of its own, and on
            // the total alone every marker — 995 in the 800 newest rollouts here — was folded away as a repeat before
            // the compaction below could see it: no Codex timeline drew a compaction.
            func usage(_ key: String) -> [Int] {
                ["input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens", "total_tokens"]
                    .map { (info[key] as? [String: Any])?.int($0) ?? -1 }
            }
            let total = usage("total_token_usage")
            let cumulative = total + usage("last_token_usage")
            if let lastCumulative, cumulative == lastCumulative, total.contains(where: { $0 >= 0 }) { return }
            lastCumulative = cumulative
            let index = timeline.points.count + 1
            if reading.justCompacted {
                // `justCompacted` is `input_tokens == 0` with `total_tokens > 0`: the history Codex kept, not
                // a zero. 519 such markers in the 400 newest rollouts here.
                let from = previous ?? reading.tokens
                timeline.gaps.append(TimelineGap(beforeIndex: index,
                                                 cause: .compaction(trigger: "codex", preTokens: from,
                                                                    postTokens: reading.tokens,
                                                                    droppedTokens: max(0, from - reading.tokens)),
                                                 from: from, to: reading.tokens))
            }
            timeline.points.append(RequestPoint(index: index, requestKey: "turn \(index)",
                                                at: ClaudeTranscripts.date(d.string("timestamp")),
                                                context: reading.tokens, model: record.models.first,
                                                parts: [RequestPart(kind: .baseline, tokens: reading.tokens, label: "turn")],
                                                isBaseline: reading.justCompacted))
            previous = reading.tokens
        }

        if size > Int64(fullScanBytes) {
            timeline.isComplete = false
            if let tail = JSONL.tail(of: rollout, bytes: tailScanBytes) {
                JSONL.forEachLine(in: tail) { consume($0); return true }
                // `min`, so the sentence never claims to have read more of the file than the file holds.
                timeline.truncationReason = "read from the last \(Format.bytes(min(size, Int64(tailScanBytes)))) of a \(Format.bytes(size)) rollout"
            } else {
                timeline.truncationReason = "rollout tail could not be read"
                timeline.readStoppedEarly = true
            }
        } else {
            let complete = JSONL.forEachLine(at: rollout) { line in consume(line); return true }
            if !complete {
                timeline.isComplete = false
                timeline.truncationReason = "rollout read stopped before its end"
                timeline.readStoppedEarly = true
            }
        }
        // `measuredGrowth` and `attributedGrowth` stay at zero, so `agreement` is nil: there is no split to
        // agree with, and a 0 / N ratio would render as "parts run 100 % below the counter".
        return timeline
    }
}

// MARK: - The collector

/// Everything the split needs from one Claude transcript, gathered during the walk `ClaudeTranscripts.parse`
/// already performs.
///
/// A second walk was the alternative and was rejected: the two would have to agree, record type by record
/// type, about what counts as content sent to the model — and the one place they would drift is exactly the
/// place the accuracy rests on (`isMeta` and `<tag>`-prefixed user text). `parse` takes this as an optional
/// parameter and leaves every hook untouched when it is nil, so an index pass over this Mac's 1.3 GB of
/// transcripts pays none of the character counting or text extraction below.
///
/// A class, not a struct: `parse` hands it to a non-escaping line closure and the caller reads it afterwards.
/// It is not `Sendable` and does not need to be — it is created, filled and consumed inside one call.
final class TimelineCollector {
    /// One billed request, in the order its first record appeared.
    struct Request {
        var key: String
        var firstRecord: Int
        var at: Date?
        var context: Int
        var output: Int
        /// nil where the build wrote no `output_tokens_details.thinking_tokens`.
        var thinking: Int?
        var model: String?
        var effort: String?
        /// Characters of assistant `text` blocks and of `tool_use` inputs, which is how the vendor's single
        /// output total is split between "said" and "wrote".
        var textChars = 0
        var toolUseChars = 0
    }

    /// One record between two requests, already converted to the parts it contributes.
    struct Item {
        var index: Int
        var parts: [RequestPart] = []
        var surfacedToolNames: [String] = []
        /// The `uuid` of the deferred-tools delta that recorded `surfacedToolNames`, which is what a later
        /// `deferred_tools_record` names when it marks the delta as a name-only announcement.
        var announcementID: String? = nil
        /// Tools a ToolSearch result loaded that the calibration cannot size yet.
        var unsizedDefinitionNames: [String] = []
        /// Set only by a `system`/`compact_boundary` record.
        var compaction: TimelineGap.Cause? = nil
        /// The slash command a `<command-name>` record named. `/model` and `/effort` rebuild the cached
        /// prefix, which is the only explanation Herdway has for 7 of this Mac's 13 Claude context drops.
        var command: String? = nil
    }

    private let calibration: ToolTokenCalibration
    private var requests: [String: Request] = [:]
    private var order: [String] = []
    private var current: String? = nil
    private(set) var items: [Item] = []
    /// True once any request in this transcript carried the vendor's thinking counter. A request without one
    /// in a transcript that has them is a request that did no reasoning; a transcript with none at all is a
    /// build that did not count it, which is a different sentence.
    private(set) var sawThinkingCounter = false
    /// Deferred-tools deltas Claude Code recorded as name-only announcements, by `uuid`, from every
    /// `deferred_tools_record` in the transcript. 167 of this Mac's 327 deltas with surfaced names on
    /// 2026-09-24, all on 2.1.280; the record type carries no such list on 2.1.272.
    private(set) var nameOnlyAnnouncements: Set<String> = []
    /// Where each `deferred_tools_record` sits and the definitions it lists as sent. A record lists a
    /// definition only when it is new or changed, so a name missing from every later record proves nothing.
    private(set) var recordedDefinitions: [(index: Int, names: Set<String>)] = []

    /// What Claude Code's own records say became of a deferred-tools delta's surfaced names.
    enum Announcement { case nameOnly, sent, unrecorded }

    /// Name-only when a record marks the delta so; sent when a later record lists every surfaced name among
    /// the definitions its requests sent — 115 of this Mac's 327 deltas, 53 of them on 2.1.280; otherwise
    /// unrecorded, which is what every delta was before these records existed.
    func announcement(of item: Item) -> Announcement {
        if let id = item.announcementID, nameOnlyAnnouncements.contains(id) { return .nameOnly }
        let names = Set(item.surfacedToolNames)
        if recordedDefinitions.contains(where: { $0.index > item.index && names.isSubset(of: $0.names) }) { return .sent }
        return .unrecorded
    }

    init(calibration: ToolTokenCalibration) { self.calibration = calibration }

    /// Requests in first-seen order, dropping any that never reported a context. Sorted by first record so
    /// the spans are non-overlapping — the grouping rule `RequestUsage` documents.
    func orderedRequests() -> [Request] {
        order.compactMap { requests[$0] }.filter { $0.context > 0 }.sorted { $0.firstRecord < $1.firstRecord }
    }

    // MARK: Hooks, called from ClaudeTranscripts.parse

    func assistant(index: Int, key: String, at: Date?, context: Int, output: Int, thinking: Int?, model: String?, effort: String?) {
        current = key
        if thinking != nil { sawThinkingCounter = true }
        if var existing = requests[key] {
            // The streaming-placeholder rule, unchanged: in the newer sub-agent format the non-final records
            // carry a 6-token placeholder and only the last one carries the total. `firstRecord` never moves.
            if output >= existing.output {
                existing.output = output; existing.context = context; existing.thinking = thinking; existing.model = model
            }
            if existing.effort == nil { existing.effort = effort }
            if existing.at == nil { existing.at = at }
            requests[key] = existing
        } else {
            requests[key] = Request(key: key, firstRecord: index, at: at, context: context, output: output,
                                    thinking: thinking, model: model, effort: effort)
            order.append(key)
        }
    }

    /// Characters this assistant record wrote, added to the request it belongs to.
    func assistantChars(text: Int, toolUse: Int) {
        guard let current, var r = requests[current] else { return }
        r.textChars += text; r.toolUseChars += toolUse
        requests[current] = r
    }

    func toolResult(index: Int, tool: String, chars: Int, imageTokens: Int, path: String?, references: [String] = []) {
        var item = Item(index: index)
        if chars > 0 {
            item.parts.append(RequestPart(kind: .toolResult, tokens: calibration.tokens(chars: chars, results: 1, tool: tool),
                                          label: tool, path: path))
        }
        if imageTokens > 0 {
            item.parts.append(RequestPart(kind: .image, tokens: imageTokens, label: tool, path: path))
        }
        // A ToolSearch result is `tool_reference` blocks and no text, and the API expands each into the named
        // tool's definition. The names that have been measured are sized at their median load; the rest are
        // named beside whatever growth stays unexplained, never guessed at.
        if !references.isEmpty {
            let loaded = calibration.definitions(for: references)
            if loaded.tokens > 0 {
                let noun = loaded.sized.count == 1 ? "definition" : "definitions"
                item.parts.append(RequestPart(kind: .toolDefinitions, tokens: loaded.tokens,
                                              label: "\(loaded.sized.joined(separator: ", ")) \(noun) (calibrated)"))
            }
            item.unsizedDefinitionNames = loaded.unsized
        }
        guard !item.parts.isEmpty || !item.unsizedDefinitionNames.isEmpty else { return }
        items.append(item)
    }

    /// A user record's text, whether or not the record itself counts as one of the user's turns.
    ///
    /// Harness metadata and markup also take context. A skill launch writes its whole body as one `isMeta` record:
    /// 922,977 characters in record 74 of `962b7998-…` on this Mac, whose surrounding pair grew 349,843
    /// tokens against the 347 attributed while it was dropped.
    func userText(index: Int, text: String, isMeta: Bool) {
        guard !text.isEmpty else { return }
        var item = Item(index: index)
        let total = TokenEstimator.estimate(text, kind: .prose)
        if isMeta || text.hasPrefix("<") {
            var markup = total
            if !isMeta {
                item.command = TranscriptRecords.claudeCommandName(text)
                if let words = RecapReader.promptText(text) {
                    let typed = min(total, TokenEstimator.estimate(words, kind: .prose))
                    item.parts.append(RequestPart(kind: .prompt, tokens: typed))
                    markup -= typed
                }
            }
            if markup > 0 { item.parts.append(RequestPart(kind: .injected, tokens: markup, label: Self.firstTagName(text) ?? "meta")) }
        } else {
            item.parts.append(RequestPart(kind: .prompt, tokens: total))
        }
        items.append(item)
    }

    /// A record that is neither an assistant nor a user message: an attachment, a system note, a compaction
    /// boundary, or one of the bookkeeping types that contribute nothing.
    func otherRecord(index: Int, line: Data) {
        let kind = JSONL.string(line, topLevelKey: "type")
        let isAttachment = kind == "attachment"
        let isSystem = kind == "system"
        // Replaced by the next request's copy, so it is no part of the growth between two requests — see
        // `ClaudeTranscripts.isTransientAttachment`. Counted, it was 0.7 % of this Mac's measured growth in
        // bands that named a cause for tokens that never arrived.
        if isAttachment, ClaudeTranscripts.isTransientAttachment(line) { return }
        guard isAttachment || isSystem, let d = JSONL.object(line) else { return }
        if isAttachment, let a = d["attachment"] as? [String: Any] {
            // Tool discovery can add definitions to the conversation after request one. The delta names the
            // surfaced tools, but its rendered text is only a short announcement, not their full schemas.
            // Keep that fact separate from estimated token parts instead of pricing the announcement as a
            // definition or assigning the entire unexplained counter change to it.
            if a.string("type") == "deferred_tools_delta",
               let surfaced = a["surfacedNames"] as? [String], !surfaced.isEmpty {
                items.append(Item(index: index, surfacedToolNames: surfaced, announcementID: d.string("uuid")))
            }
            // Claude Code's own account of what its requests sent. It renders nothing to the model, and it is
            // where a delta whose names went out without their definitions is marked as such.
            if a.string("type") == "deferred_tools_record" {
                nameOnlyAnnouncements.formUnion((a["nameOnlyAnnouncements"] as? [String]) ?? [])
                let sent = Set(((a["entries"] as? [[String: Any]]) ?? []).compactMap { $0.string("name") })
                if !sent.isEmpty { recordedDefinitions.append((index, sent)) }
            }
            // What the model receives is the rendered attachment. Builds from 2.1.272 on record it verbatim
            // beside the attachment, under `rendered`; for older records these fields are what carries it.
            // `environment`, `session_context` and `bash_output_audience_note` exist only in rendered form, and
            // an `environment` record measured 96 tokens of growth that the fields put at nothing.
            var body = Self.renderedText(d["rendered"])
            if body.isEmpty {
                for key in ["content", "text", "prompt", "snippet"] { body += a.string(key) ?? "" }
                for key in ["addedLines", "removedLines"] {
                    if let lines = a[key] as? [String] { body += lines.joined(separator: "\n") }
                }
            }
            guard !body.isEmpty else { return }
            items.append(Item(index: index, parts: [RequestPart(kind: .injected, tokens: TokenEstimator.estimate(body, kind: .prose),
                                                                label: a.string("type") ?? "attachment")]))
            return
        }
        guard d.string("type") == "system" else { return }
        if d.string("subtype") == "compact_boundary" {
            let m = d.dict("compactMetadata") ?? [:]
            items.append(Item(index: index, compaction: .compaction(trigger: m.string("trigger") ?? "auto",
                                                                    preTokens: TokenUsage.count(m.int("preTokens")),
                                                                    postTokens: TokenUsage.count(m.int("postTokens")),
                                                                    droppedTokens: TokenUsage.count(m.int("cumulativeDroppedTokens")))))
            return
        }
        let content = d.string("content") ?? ""
        guard !content.isEmpty else { return }
        items.append(Item(index: index, parts: [RequestPart(kind: .injected, tokens: TokenEstimator.estimate(content, kind: .prose),
                                                            label: "system")]))
    }

    /// The text of an attachment's `rendered` list: `[{"content": "<system-reminder>…"}]`, where a content may
    /// also be a list of text blocks. Empty when the record has none.
    static func renderedText(_ value: Any?) -> String {
        guard let items = value as? [Any] else { return "" }
        var out: [String] = []
        for item in items {
            guard let content = (item as? [String: Any])?["content"] else { continue }
            if let s = content as? String { out.append(s) }
            else if let blocks = content as? [[String: Any]] { out += blocks.compactMap { $0.string("text") } }
        }
        return out.joined(separator: "\n")
    }

    /// `<system-reminder>…` → "system-reminder". The label the injected band and the hover carry.
    static func firstTagName(_ text: String) -> String? {
        guard text.hasPrefix("<") else { return nil }
        let name = text.dropFirst().prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return name.isEmpty ? nil : String(name)
    }
}
