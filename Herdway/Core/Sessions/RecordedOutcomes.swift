import Foundation

/// What one transcript's walk gathers for the record plan (RECORD_PLAN T89–T95), fed by `ClaudeTranscripts` and
/// `CodexSessions` as they pass each record and written onto the session at the end.
///
/// Kinds, counts, places and line offsets — never a command line, an error sentence, a recap or a prompt's text, which
/// stay in the agent's own file (RECORD_PLAN §3 rule 4). The one exception the plan allows is the free text of an error
/// no catalogue entry names, cut at `TurnEnding.messageLimit`, and the command prefixes T90 counts, which are the rule
/// names Claude Code itself would write (≤ `PermissionTally.prefixLimit`).
struct RecordedOutcomes {
    /// The commands one source names, with what is needed to attach an allower that arrives later.
    struct CommandLog {
        var notes: [CommandNote] = []
        var counts: [String: Int] = [:]
        /// tool_use id → the notes it produced, so the allower that arrives with the result lands on them.
        var notesByToolUse: [String: [Int]] = [:]
        var isEmpty: Bool { counts.isEmpty }
    }

    var endings: [TurnEnding] = []
    var finishedEnding: TurnEnding?
    var lastPromptAt: Date?
    var lastTurnStartedAt: Date?
    /// Where in `endings` a Claude Code API error sits while its turn may still carry on (`noteClaudeAPIError`).
    private var unsettledError: Int?
    /// Whether a limit is the last thing Claude Code said to the model: no reply has followed the last limit ending.
    private var limitStands = false
    var permissions = PermissionTally()
    private var sawDecision = false
    private var modes = Set<String>()
    /// What ran: Claude Code's Bash calls; Codex's `CommandExecution` items.
    private(set) var commands = CommandLog()
    /// Codex rollouts written before 0.149 have no `CommandExecution` items, and for those the calls themselves are the
    /// account: `exec_command`, and the `cmd` literals the `exec` tool's JavaScript names. Kept apart and used only when
    /// the rollout holds no item, so a direct call — which has an item of its own as well — is never counted twice.
    private var codexCalls = CommandLog()
    private var sawCommandItems = false
    private var executions: SessionRecord.CommandExecutions? = .init()
    /// tool_use id → the Bash command, until its result says who allowed it. Held only that long.
    private var pendingCommands: [String: String] = [:]
    var compactions: [Compaction] = []
    /// Codex: the usage of every remote compaction request, from each `compacted` record (T95).
    var compactionUsage = TokenUsage()
    /// Codex: the `last_token_usage` of each counter since the last compaction, as `usageKey`s — how a compaction Codex
    /// ran itself, already in its running total, is told from one made on the server, which is not.
    private var countersSinceCompaction: [[Int]] = []
    private var apiMs: Double?
    private var apiWithoutRetriesMs: Double?
    private var linesAdded: Int?
    private var linesRemoved: Int?
    private var webSearches: Int?
    private var unknownModelCost: Bool?
    private var deferred: DeferredToolNames?
    /// Only the first request's announcement is T94's measurement; once a request has gone out, later attachments are
    /// tool search loading definitions as the model asks for them, which is a different question.
    private(set) var wantsDeferredTools = true
    /// The line of the last reply the model made: what says whether the newest ending is where the session stopped
    /// (`SessionRecord.lastTurnEnding`).
    private(set) var lastReplyLine: Int?
    /// The files the agent's edit tools changed (HANDOFF_PLAN T98): Claude Code's Edit and Write results, Codex's
    /// `FileChange` items.
    private(set) var edits = FileEditLog()
    /// The home folder targets are placed against. A parameter so a test can fix it.
    let home: String
    /// Every agent's own folder, which an edited file is placed against before the project. A parameter, as `home` is.
    let agentHomes: [String]

    init(home: String = FS.home.path, agentHomes: [String]? = nil) {
        self.home = home
        self.agentHomes = agentHomes ?? EditPlace.agentHomes()
    }

    // MARK: Claude Code

    /// `permissionMode` on a `permission-mode` record or a prompt: the mode the session ran in.
    mutating func notePermissionMode(_ line: Data) {
        guard modes.count < 8, let raw = JSONL.rawValue(line, topLevelKey: "permissionMode"),
              let mode = (try? JSONSerialization.jsonObject(with: raw, options: [.fragmentsAllowed])) as? String,
              !mode.isEmpty, mode.count <= 40 else { return }
        modes.insert(mode)
    }

    /// Claude Code appends a whole `cost-state` snapshot at each `/clear`, resume, background and shutdown, and the last
    /// one is the session's (its own readers keep the last per session, 2.1.294 `gQ` @192247333).
    mutating func noteCostState(_ d: [String: Any]) {
        func finite(_ key: String) -> Double? { d.double(key).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }
        apiMs = finite("totalAPIDuration")
        apiWithoutRetriesMs = finite("totalAPIDurationWithoutRetries")
        linesAdded = d.int("totalLinesAdded").map { max(0, min($0, 1 << 40)) }
        linesRemoved = d.int("totalLinesRemoved").map { max(0, min($0, 1 << 40)) }
        var searches: Int?
        for (_, v) in (d["modelUsage"] as? [String: [String: Any]]) ?? [:] {
            if let n = v.int("webSearchRequests") { searches = (searches ?? 0) + max(0, min(n, 1 << 30)) }
        }
        webSearches = searches
        unknownModelCost = d.bool("hasUnknownModelCost")
    }

    /// A Claude Code API-error record (`isApiErrorMessage`).
    ///
    /// A limit ends its turn. Any other error may not: Claude Code writes "Connection lost mid-response" and goes on with
    /// the same turn when its next request gets through — 9 of the 46 such records on one Mac were followed by a reply
    /// with no prompt between, 8 of them by three or more and a tool result (hunt of 2026-10-10). So the ending is kept
    /// unsettled until a reply (`noteClaudeReply`) takes it back or something a turn starts from (`noteClaudeInput`)
    /// lets it stand; and a request that fails again before either is the same ended turn, counted once, as its last
    /// record.
    mutating func noteClaudeAPIError(_ ending: TurnEnding) {
        if let i = unsettledError, i == endings.count - 1 { endings.removeLast() }
        unsettledError = nil
        endings.append(ending)
        if ending.kind == .limit { limitStands = true } else { unsettledError = endings.count - 1 }
    }

    /// A reply from the model — an assistant record that is not Claude Code's own (`<synthetic>`) and carries `usage`.
    /// The turn an unsettled error interrupted carried on, so it did not end there.
    mutating func noteClaudeReply(line: Int? = nil) {
        if let i = unsettledError, i == endings.count - 1 { endings.removeLast() }
        unsettledError = nil
        limitStands = false
        if let line { lastReplyLine = line }
    }

    /// A reply Codex's model wrote (a `response_item` message of the assistant's), at `line`.
    mutating func noteCodexReply(line: Int) { lastReplyLine = line }

    /// A user record that is not a tool result — a prompt, a notification, a message to a sub-agent, an interruption:
    /// what the next reply answers is this, not the request that failed, so an unsettled error stands as its turn's end.
    mutating func noteClaudeInput() { unsettledError = nil }

    /// Claude Code's own continue-at-reset belongs to the last limit before it. Armed, then resumed, cancelled or not
    /// run: the later word is what happened.
    ///
    /// An armed notice that follows a reply has no limit record of its own: the session's sub-agents met the limit, the
    /// model said so and ended its turn, and Claude Code armed the continue (1 of the 4 armed notices on one Mac). Dropped,
    /// the session's own row showed no ending and the notice's later cancellation was lost with it — or the notice landed
    /// on a limit from an earlier window. It is kept as a limit ending of its own, with the reset the notice names.
    mutating func noteAutoContinue(_ step: TurnEnding.AutoContinue, content: String = "", at: Date? = nil, line: Int = 0) {
        if step == .armed, !limitStands {
            let reset = TurnEnding.claudeAutoContinueReset(content)
            endings.append(TurnEnding(kind: .limit, sentence: .usageLimit, window: .usage, resetText: reset,
                                      resetsAt: reset.flatMap { TurnEnding.claudeReset($0, after: at) }, at: at, record: line,
                                      autoContinue: .armed))
            unsettledError = nil
            limitStands = true
            return
        }
        guard let i = endings.lastIndex(where: { $0.kind == .limit }) else { return }
        endings[i].autoContinue = step
    }

    /// The deferred tools Claude Code announced by name before the session's first request: `deferred_tools_delta`'s
    /// `addedNames` (before request one in 362 of 367 transcripts here), and any `deferred_tools_record` entry sent
    /// with `defer_loading` — all 943 here were — as deferred; an entry sent without it as sent in full.
    mutating func noteDeferredTools(_ d: [String: Any]) {
        guard wantsDeferredTools, let a = d["attachment"] as? [String: Any] else { return }
        var names = deferred ?? DeferredToolNames()
        func add(_ name: String, deferredName: Bool) {
            if deferredName {
                if names.deferred.count < DeferredToolNames.limit, !names.deferred.contains(name) { names.deferred.append(name) }
            } else if names.sent.count < DeferredToolNames.limit, !names.sent.contains(name) {
                names.sent.append(name)
            }
        }
        switch a.string("type") {
        case "deferred_tools_record":
            for entry in (a["entries"] as? [[String: Any]]) ?? [] {
                guard let name = entry.string("name")?.nonEmpty else { continue }
                add(name, deferredName: entry.bool("defer_loading") ?? true)
            }
        case "deferred_tools_delta":
            for name in a.stringArray("addedNames") ?? [] where !name.isEmpty { add(name, deferredName: true) }
        default:
            return
        }
        deferred = names
    }

    /// The first request has gone out: later attachments describe what tool search loaded, not what the session began with.
    mutating func noteRequest() { wantsDeferredTools = false }

    /// A `permissionDecision` for the calls whose results the record carries.
    mutating func noteDecision(_ decision: PermissionSource, toolUses: [String]) {
        sawDecision = true
        for _ in toolUses.isEmpty ? [""] : toolUses { permissions.add(decision) }
        for id in toolUses {
            for i in commands.notesByToolUse[id] ?? [] { commands.notes[i].allowedBy = decision }
            if let command = pendingCommands.removeValue(forKey: id) {
                for prefix in PromptPrefix.rules(for: command) {
                    if decision.byPerson && decision.accepted { permissions.noteApproved(prefix) }
                    if !decision.accepted { permissions.noteRefused(prefix) }
                }
            }
        }
    }

    /// Claude Code's own word for a refused call (`toolDenialKind`), from 2.1.257 on.
    mutating func noteDenialKind(_ line: Data) {
        guard let raw = JSONL.rawValue(line, topLevelKey: "toolDenialKind"),
              let kind = (try? JSONSerialization.jsonObject(with: raw, options: [.fragmentsAllowed])) as? String,
              !kind.isEmpty, kind.count <= 40 else { return }
        permissions.denialKinds[kind, default: 0] += 1
    }

    /// One Bash tool call: its kinds, counted, and — under the cap — a note each, with where its targets were.
    mutating func noteCommand(_ command: String, toolUse: String?, cwd: String?, project: String?, at: Date?, line: Int) {
        if let toolUse { pendingCommands[toolUse] = command }
        Self.log(command, into: &commands, toolUse: toolUse, cwd: cwd, project: project, home: home, at: at, line: line)
    }

    /// One Edit, Write or notebook call and the record beside its result: a change to `path`, or a call that changed
    /// nothing. The path is the one the tool's own record names, where it names one; the one the model asked for
    /// otherwise — the two agree on all 3,637 results read here. A relative path is joined to the folder the record ran in.
    mutating func noteClaudeEdit(tool: String, path: String?, result: ClaudeEdits.Result?, isError: Bool, inputEdits: Int = 1,
                                 cwd: String?, project: String?, at: Date?, line: Int) {
        guard let named = ClaudeEdits.filePath(result)?.nonEmpty ?? path?.nonEmpty else { return }
        guard let absolute = EditPaths.absolute(named, cwd: cwd) else { return }
        edits.add(ClaudeEdits.tally(tool: tool, result: result, isError: isError, inputEdits: inputEdits), path: absolute,
                  place: EditPlace.of(absolute, project: project, home: home, agentHomes: agentHomes), at: at, line: line)
    }

    // MARK: Codex

    /// The files of one `FileChange` item, each placed against the thread's folder.
    mutating func noteCodexChanges(_ changes: [CodexEdits.Change], project: String?, at: Date?, line: Int) {
        for change in changes {
            edits.add(change.tally, path: change.path,
                      place: EditPlace.of(change.path, project: project, home: home, agentHomes: agentHomes), at: at, line: line)
        }
    }

    /// A command Codex ran (`CommandExecution`). One it declined is listed as declined, so a refusal is not read as a run.
    mutating func noteCodexExecution(_ execution: CodexCommands.Execution, project: String?, at: Date?, line: Int) {
        sawCommandItems = true
        switch execution.status {
        case .completed: executions?.run += 1
        case .failed:
            executions?.run += 1
            executions?.failed += 1
        case .declined: break
        case nil: executions = nil
        }
        let command = execution.command
        let first = commands.notes.count
        Self.log(command.text, into: &commands, toolUse: nil, cwd: command.workdir ?? project, project: project, home: home, at: at, line: line)
        if execution.status == .declined {
            for i in first..<commands.notes.count { commands.notes[i].allowedBy = PermissionSource(decision: "reject", source: "declined") }
        }
    }

    /// A command Codex was asked to run by a call — kept for a rollout with no `CommandExecution` items (before 0.149).
    mutating func noteCodexCall(_ command: String, cwd: String?, project: String?, at: Date?, line: Int, named: Bool) {
        Self.log(command, into: &codexCalls, toolUse: nil, cwd: cwd, project: project, home: home, at: at, line: line, named: named)
    }

    /// A counter (`token_count` with `info`): its `last_token_usage`, kept until the next compaction.
    mutating func noteCodexCounter(last: [String: Any]?) {
        guard let last else { return }
        countersSinceCompaction.append(Self.usageKey(last))
        if countersSinceCompaction.count > 8 { countersSinceCompaction.removeFirst() }
    }

    /// The five figures Codex writes for one request's usage, in a fixed order, for telling two records of it apart.
    static func usageKey(_ usage: [String: Any]) -> [Int] {
        ["input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens", "total_tokens"].map { TokenUsage.count(usage.int($0)) }
    }

    /// A `compacted` record: one compaction, and — for a remote compaction — the usage of the request that made it (T95).
    ///
    /// Remote compaction (OpenAI's, the default) writes its request's usage only here and in `token_usage_record`: its
    /// `token_count` carries the total on unchanged (codex-rs `compact_remote_v2.rs`), and none of the 572 here reached
    /// the counter in any version from 0.153.1 to 0.162. A compaction Codex runs itself (`compact.rs`, a provider without
    /// remote compaction) adds its request to the counter first — a counter whose `last_token_usage` is the compaction's
    /// own, 53 of 53 here — and then writes the same `compaction_response_id`, so the response id cannot tell the two
    /// apart (625 of 625 match): the counter can. A record whose usage is the request's own and appeared as no counter
    /// since the last compaction is added here; one that did is already in the total (found by the independent review).
    mutating func noteCodexCompaction(_ payload: [String: Any], at: Date?, line: Int) {
        compactions.append(Compaction(trigger: nil, durationMs: nil, preTokens: nil, postTokens: nil, droppedTokens: nil, at: at, record: line))
        let counted = countersSinceCompaction
        countersSinceCompaction = []
        guard let response = payload.string("compaction_response_id")?.nonEmpty,
              let record = payload.dict("latest_token_usage_record"), record.string("response_id") == response,
              let usage = record.dict("usage"), !counted.contains(Self.usageKey(usage)) else { return }
        let input = TokenUsage.count(usage.int("input_tokens"))
        let cached = min(input, TokenUsage.count(usage.int("cached_input_tokens")))
        compactionUsage += TokenUsage(input: input - cached, output: TokenUsage.count(usage.int("output_tokens")), cacheRead: cached,
                                      cacheWrite5m: 0, cacheWrite1h: 0, reasoning: TokenUsage.count(usage.int("reasoning_output_tokens")))
    }

    // MARK: Both

    static func log(_ command: String, into log: inout CommandLog, toolUse: String?, cwd: String?, project: String?, home: String,
                            at: Date?, line: Int, named: Bool = false) {
        for match in CommandReview.review(command, cwd: cwd, project: project, home: home) {
            log.counts[match.kind.rawValue, default: 0] += 1
            guard log.notes.count < CommandNote.limit else { continue }
            var places: [CommandReview.Place] = []
            for t in match.targets where !places.contains(t.place) { places.append(t.place) }
            log.notes.append(CommandNote(kind: match.kind, places: places, record: line, at: at, named: named))
            if let toolUse { log.notesByToolUse[toolUse, default: []].append(log.notes.count - 1) }
        }
    }

    /// Writes what was gathered onto the record. Everything this reader looks for is set, empty where nothing was
    /// found, so a session that was read is never mistaken for one that was not.
    func apply(to rec: inout SessionRecord, agent: AgentKind) {
        rec.endings = endings
        let shown = agent == .codex && !sawCommandItems ? codexCalls : commands
        rec.commandNotes = shown.notes
        rec.commandCounts = shown.counts
        rec.commandExecutions = agent == .codex && sawCommandItems ? executions : nil
        rec.compactions = compactions
        rec.lastReplyLine = lastReplyLine
        rec.finishedEnding = finishedEnding
        rec.lastPromptAt = lastPromptAt
        rec.lastTurnStartedAt = lastTurnStartedAt
        rec.fileEdits = edits.tallies
        rec.fileEditsBeyondCap = edits.beyondCap > 0 ? edits.beyondCap : nil
        switch agent {
        case .claude:
            rec.prompts = sawDecision || permissions.denialResults > 0 || !permissions.denialKinds.isEmpty ? permissions : nil
            rec.permissionModes = modes.isEmpty ? nil : modes.sorted()
            rec.apiMs = apiMs
            rec.apiWithoutRetriesMs = apiWithoutRetriesMs
            rec.linesAdded = linesAdded
            rec.linesRemoved = linesRemoved
            rec.webSearches = webSearches
            rec.vendorCostPartial = unknownModelCost
            rec.deferredTools = deferred
        default:
            rec.compactionUsage = compactionUsage == TokenUsage() ? nil : compactionUsage
        }
    }
}
