import Foundation

/// One configuration switch that shapes tokens, latency or limits, in two columns: what the file says, and
/// what the records say the sessions actually ran with.
///
/// The two are not the same question, and on this Mac they disagree about the one that matters most.
/// `~/.claude/settings.json` says `effortLevel: xhigh` and pins `claude-opus-5` to `high`; 37,714 of the
/// 49,754 requests the sessions recorded (76 %) ran at `max`, and 79 % ran at something other than the level
/// the file asks for (measured 2026-09-06). The level is set in the CLI and stored somewhere Herdway does not
/// read, so the transcript is the only reliable account of it — which is why round 2, having read the file
/// alone, reported the wrong level.
///
/// Nothing here writes anything. Each row names the file that would have to be edited, and says where its
/// effective reading was measured, so a disagreement can be checked rather than believed.
struct SwitchRecord: Identifiable, Hashable, Sendable {
    /// Whether the file and the records agree.
    ///
    /// `notComparable` is the honest answer whenever one of the two is missing, or when they are different
    /// units — a retention in days against a measured depth in days is comparable; a budget fraction against
    /// a listing in characters is not. It is also the answer for a measurement against a threshold, such as a
    /// cold start over a start-up timeout: that is not a file and a record disagreeing about a value, and
    /// counting it as one put a slow server into the "N switches differ from their files" headline.
    enum Agreement: String, Codable, Sendable {
        case agrees, disagrees, notComparable
    }

    var id: String { rowID ?? "\(agent.rawValue)|\(key)|\(sourceFile ?? "-")" }
    var agent: AgentKind
    /// The key exactly as it appears in the file, so it can be searched for there.
    var key: String
    var title: String
    /// One line on what the switch changes.
    var effect: String
    /// What the file says, or nil when no file sets it.
    var configured: String?
    /// What applies when nothing sets it, where the agent documents one.
    var configuredDefault: String?
    /// The file that sets it, or the file that would.
    var sourceFile: String?
    /// What the records say. nil when nothing records it.
    var effective: String?
    /// Where the effective reading was measured, in one clause.
    var effectiveSource: String?
    /// Why there is no effective reading, when there is none. Never a guess in its place.
    var effectiveGap: String?
    var agreement: Agreement = .notComparable
    var note: String?
    /// An identity for rows whose (agent, key, file) triple is not unique.
    ///
    /// One row per MCP server carries the server's name in its key, and two servers of one agent can share a
    /// name — a `github` in `~/.claude.json` and a `github` in a project's `.mcp.json`, or a plugin's beside
    /// the user's own. Neither names a file when nothing configures its timeout, so the two rows had the same
    /// id, and a duplicate id silently drops a row from a SwiftUI `ForEach` — the same defect `QuotaWindow.id`
    /// was given a discriminator for.
    var rowID: String? = nil
    /// What the glyph between the two columns means on *this* row, where the generic sentence would overclaim.
    ///
    /// `agrees` reads "the file and the records say the same thing", which is right for a value against the
    /// same value and wrong for a check against a bound: transcript retention marks a 30-day setting as agreeing
    /// with a store 0 days deep, because deleting on a schedule bounds the store rather than fixing it. The
    /// state is the right one — a shallower store is not a disagreement — but the hover has to say what was
    /// actually compared, which is the same conflation the three glyphs were separated to stop.
    var agreementDetail: String? = nil

    var configuredDisplay: String {
        if let configured { return configured }
        if let configuredDefault { return "\(configuredDefault) (default; not set)" }
        return "not set"
    }
    var effectiveDisplay: String { effective ?? "not recorded" }
}

/// Builds the switch list: every setting Herdway can name a number for, with the value the records show.
enum SwitchInventory {
    /// What the records say a reasoning-effort switch was actually set to, for one agent.
    ///
    /// Sessions and the runs they spawned are counted separately, because they are two populations and they
    /// do not agree. Measured on this Mac (2026-09-06): of the 381 Claude sessions in the window, 337 record
    /// a level and they ran at `max` on 37,714 of 49,754 requests (76 %), while the runs those sessions
    /// spawned ran at `xhigh` on 20,709 and `high` on 17,442 of 42,102 across 1,573 of 1,646 files — a
    /// spawned run does not inherit the level of the session that started it, and pooling the two turns a
    /// 76 % into a 45 % that describes neither.
    ///
    /// Within a population it is one vote per request (Claude) or per turn (Codex), never per transcript
    /// line: one long request writes forty assistant records and would otherwise outvote a whole session.
    ///
    /// Three states, not two, on the record side: a record that carried a level, one Herdway read that
    /// carried none, and one Herdway never read in full. Only the first two can be in a ratio. Codex rollouts
    /// older than 14 days are read from the tail alone — 1,187 of this Mac's 1,630 threads inside a 90-day
    /// window — and counting those as "Codex recorded no level" reported a gap Herdway had created itself.
    struct EffortUsage: Sendable {
        struct Level: Identifiable, Sendable {
            var id: String { level }
            let level: String
            /// Votes: requests for Claude Code, turns for Codex. Never transcript lines.
            let votes: Int
            /// Records whose own most-used level is this one.
            let records: Int
        }

        /// One population — the sessions a person started, or the runs those sessions spawned.
        ///
        /// Two tallies, never added together. `levels` counts votes actually read from the records — a
        /// request for Claude Code, a `turn_context` for Codex — and is what the percentage divides.
        /// `threadWideLevels` counts threads whose level came from one thread-wide setting (Codex's
        /// `thread_settings_applied`, or `threads.reasoning_effort` in its state database): those are single
        /// observations about how a thread was configured, not turns anybody counted, and pouring them into
        /// the same total produced "xhigh on 1.2K of 1.2K turns (100 %)" out of zero turns read.
        struct Population: Sendable {
            /// Most-used first, from per-turn/per-request records.
            var levels: [Level] = []
            var votes = 0
            /// Most-used first, from thread-wide settings. One observation per record.
            var threadWideLevels: [Level] = []
            /// Records Herdway read that carried a level, and those it read that carried none.
            var recordsWithLevel = 0
            var recordsWithoutLevel = 0
            /// Records Herdway read only in part, so they could not carry one. Counted apart from
            /// `recordsWithoutLevel` because "the agent wrote no level" and "Herdway did not read the file"
            /// are different facts, and 1,187 of this Mac's 1,630 Codex threads are the second.
            var recordsNotRead = 0
            /// Records whose level changed while they ran.
            var mixedRecords = 0
            /// Records whose level is one thread-wide setting rather than a per-turn tally.
            var threadWideRecords: Int { threadWideLevels.reduce(0) { $0 + $1.records } }
            /// Records that carried a level Herdway counted turn by turn — the population `levels` is drawn
            /// from, and therefore the only denominator the "in N of M" clause may take.
            ///
            /// `recordsWithLevel` counts a thread-wide setting as a level too, and 510 of this Mac's 648
            /// Codex threads are that. Dividing by it read "xhigh … in 126 of 648 threads that recorded one"
            /// — 19 % — for a level that 126 of the 138 threads with a turn tally actually ran at, while the
            /// clause immediately after it said those 510 were "not counted in the turns above". They were
            /// not in the numerator either.
            var recordsWithCountedLevel: Int { recordsWithLevel - threadWideRecords }

            /// The level to report for this population: the one its records ran at where they were read, and
            /// otherwise the one its threads were set to. Both are the effective level; they differ in what
            /// they are evidence of, which every sentence built from them states.
            var dominant: Level? { levels.first ?? threadWideLevels.first }
            /// True when there is no per-turn evidence at all, so `dominant` is a setting rather than a count.
            var dominantIsThreadWide: Bool { levels.isEmpty && !threadWideLevels.isEmpty }
            /// The denominator of the "in N of M" clause: records Herdway actually read to a level or read and
            /// found none. A record it never read cannot be in the ratio, only in the sentence beside it.
            var recordsRead: Int { recordsWithLevel + recordsWithoutLevel }

            /// Why there is no reading at all, when there is none — separating what the agent did not write
            /// from what Herdway did not read.
            func gap(noun: String) -> String? {
                guard dominant == nil else { return nil }
                // `noun` is plural; one record needs the singular and its own verb, and these sentences are
                // shown to the user beside a count of one often enough to matter.
                let one = noun.hasSuffix("s") ? String(noun.dropLast()) : noun
                func records(_ n: Int) -> String { "\(n) \(n == 1 ? one : noun)" }
                if recordsNotRead > 0 {
                    return records(recordsNotRead) + " of \(recordsNotRead + recordsRead) \(recordsNotRead == 1 ? "was" : "were") read from the tail only and carr\(recordsNotRead == 1 ? "ies" : "y") no level either way"
                        + (recordsWithoutLevel > 0 ? "; the \(recordsWithoutLevel) read in full record none" : "")
                }
                guard recordsWithoutLevel > 0 else { return nil }
                return records(recordsWithoutLevel) + " \(recordsWithoutLevel == 1 ? "was" : "were") read in full and none records a level"
            }

            /// "max on 37.7K of 49.8K requests (76%), in 250 of 337 sessions that recorded one".
            func phrase(noun: String, unit: String) -> String? {
                guard let d = dominant else { return nil }
                var s: String
                if votes > 0 {
                    s = "\(d.level) on \(Format.tokens(d.votes)) of \(Format.tokens(votes)) \(unit) (\(Format.percent(Double(d.votes) / Double(votes))))"
                    // Named by the unit as well as counted by it: "of 138 threads that recorded one" would
                    // still read as though the 510 thread-wide ones had been left out of the noun, not just
                    // out of the number.
                    let perUnit = unit.hasSuffix("s") ? String(unit.dropLast()) : unit
                    s += ", in \(d.records) of \(recordsWithCountedLevel) \(noun) that recorded one per \(perUnit)"
                    if levels.count > 1 {
                        s += "; also " + levels.dropFirst().prefix(3).map { "\($0.level) \(Format.tokens($0.votes))" }.joined(separator: ", ")
                    }
                    if mixedRecords > 0 { s += "; \(mixedRecords) changed level part-way" }
                } else {
                    // No turn was read, so nothing may be stated in turns: the unit here is the thread and
                    // the evidence is the setting it was started with.
                    s = "\(d.level) in \(d.records) of \(threadWideRecords) \(noun), from the level \(noun == "threads" || noun == "child threads" ? "Codex" : "the agent") records for the thread itself"
                    if threadWideLevels.count > 1 {
                        s += "; also " + threadWideLevels.dropFirst().prefix(3).map { "\($0.level) \($0.records)" }.joined(separator: ", ")
                    }
                    s += "; no turn of them was read"
                }
                var extras: [String] = []
                if votes > 0, threadWideRecords > 0 {
                    extras.append("\(threadWideRecords) more carry only the level their thread was set to, which is not counted in the \(unit) above")
                }
                if recordsWithoutLevel > 0 { extras.append("\(recordsWithoutLevel) recorded none") }
                if recordsNotRead > 0 { extras.append("\(recordsNotRead) were not read in full, so they carry no level either way") }
                if !extras.isEmpty { s += " (\(extras.joined(separator: "; ")))" }
                return s
            }
        }

        let agent: AgentKind
        let sessions: Population
        let spawnedRuns: Population

        /// The level to compare the file against: the one the user's own sessions ran at. nil when only the
        /// spawned runs recorded one — their level is a different population's and must not be reported as
        /// the user's, which is what a fallback here would have done.
        var dominant: Level? { sessions.dominant }

        /// What a record of this agent counts in: Claude Code stamps `effort` per request; Codex writes it
        /// per `turn_context`, and one Codex turn contains several API requests.
        var unit: String { agent == .codex ? "turns" : "requests" }
        var recordNoun: String { agent == .codex ? "threads" : "sessions" }
        var childNoun: String { agent == .codex ? "child threads" : "spawned runs" }

        /// The whole reading, sessions first and spawned runs named as their own population.
        var summary: String? {
            let own = sessions.phrase(noun: recordNoun, unit: unit)
            guard let own else {
                // The user's own records produced nothing. Say why before reporting someone else's — the gap
                // may be Herdway's (a rollout read from the tail) rather than the agent's.
                guard let spawned = spawnedRuns.phrase(noun: childNoun, unit: unit) else { return nil }
                let why = sessions.gap(noun: recordNoun).map { "\($0). " } ?? ""
                return why + "Only the \(childNoun) recorded a level: " + spawned
            }
            guard let spawned = spawnedRuns.phrase(noun: childNoun, unit: unit) else { return own }
            let clause = agent == .codex ? "The child threads those threads spawned" : "The runs those sessions spawned"
            return own + ". \(clause) ran at " + spawned
                + " — a spawned run does not inherit the level of the \(agent == .codex ? "thread" : "session") that started it"
        }

        static func measure(agent: AgentKind, sessions all: [SessionRecord]) -> EffortUsage {
            func population(_ records: [SessionRecord]) -> Population {
                var p = Population()
                var votesByLevel: [String: Int] = [:]
                var recordsByLevel: [String: Int] = [:]
                var threadWideByLevel: [String: Int] = [:]
                for s in records {
                    guard !s.effortByLevel.isEmpty else {
                        if s.transcriptFullyParsed { p.recordsWithoutLevel += 1 } else { p.recordsNotRead += 1 }
                        continue
                    }
                    p.recordsWithLevel += 1
                    guard !s.effortIsThreadWide else {
                        // One observation about how the thread was configured. It is not a turn and must not
                        // be counted as one; `phrase` reports it in threads.
                        if let d = s.dominantEffort { threadWideByLevel[d, default: 0] += 1 }
                        continue
                    }
                    if s.effortIsMixed { p.mixedRecords += 1 }
                    for (level, n) in s.effortByLevel { votesByLevel[level, default: 0] += n; p.votes += n }
                    if let d = s.dominantEffort { recordsByLevel[d, default: 0] += 1 }
                }
                p.levels = votesByLevel
                    .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                    .map { Level(level: $0.key, votes: $0.value, records: recordsByLevel[$0.key] ?? 0) }
                p.threadWideLevels = threadWideByLevel
                    .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                    .map { Level(level: $0.key, votes: 0, records: $0.value) }
                return p
            }
            let mine = all.filter { $0.agent == agent }
            return EffortUsage(agent: agent,
                               sessions: population(mine.filter { !$0.isChild }),
                               spawnedRuns: population(mine.filter(\.isChild)))
        }
    }

    /// The model an agent's records were actually produced by, most turns first.
    ///
    /// Ties go to the name, as `SessionRecord.effortRanking` breaks them. `byModel.max(by:)` returned the first
    /// maximum in the dictionary's own order, which Swift seeds per process, so two models with the same turn
    /// count named a different model on each launch — measured, 6 and 4 times in ten runs — and the choice is
    /// not only the Model row's text: the effort row compares the file with the level `modelSettings` pins for
    /// *this* model, so its agreement could flip between launches with no record changing.
    private static func effectiveModel(agent: AgentKind, sessions: [SessionRecord]) -> (raw: String, name: String, share: String)? {
        var byModel: [String: Int] = [:]
        for s in sessions where s.agent == agent {
            // A record lists its models most-used first; weight by turns so a long session outweighs a short one.
            guard let m = s.models.first else { continue }
            byModel[m, default: 0] += max(1, s.turns)
        }
        let total = byModel.values.reduce(0, +)
        guard total > 0,
              let top = byModel.sorted(by: { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }).first else { return nil }
        return (top.key, Pricing.displayName(top.key), Format.percent(Double(top.value) / Double(total)))
    }

    /// Whether a configured model name and a measured one are the same model.
    ///
    /// They are written differently by design: `settings.json` here says `opus[1m]`, an alias Claude Code
    /// resolves at run time, while the records say `claude-opus-5[1m]`. Herdway cannot resolve an alias, so it
    /// says "matches" only when the two names contain one another once the vendor prefix and the window
    /// suffix are gone, and otherwise says nothing — showing both names is honest; calling a file wrong about
    /// a name it does not own is not.
    ///
    /// Containment counts only when the shorter name carries no version at all: an alias such as `opus` stands for
    /// whichever Opus is current, but `gpt-5.1-codex` does not stand for `gpt-5.1-codex-max`, nor `sonnet-4` for
    /// `sonnet-4-5`, and plain containment called each of those pairs the same model.
    static func modelAgreement(configured: String?, effective: String?) -> SwitchRecord.Agreement {
        guard let c = normalisedModel(configured), let e = normalisedModel(effective) else { return .notComparable }
        if c == e { return .agrees }
        let (shorter, longer) = c.count <= e.count ? (c, e) : (e, c)
        return !shorter.contains(where: \.isNumber) && longer.contains(shorter) ? .agrees : .notComparable
    }

    private static func normalisedModel(_ name: String?) -> String? {
        guard var t = name?.lowercased() else { return nil }
        if let bracket = t.firstIndex(of: "[") { t = String(t[t.startIndex..<bracket]) }
        for prefix in ["claude-", "anthropic/", "openai/"] where t.hasPrefix(prefix) { t = String(t.dropFirst(prefix.count)) }
        // A release stamp is the same model: `haiku-4-5-20251001` is `haiku-4-5`, `gpt-4.1-2025-04-14` is `gpt-4.1`.
        if let stamp = t.range(of: #"[-@](\d{8}|\d{4}-\d{2}-\d{2})$"#, options: .regularExpression) { t = String(t[..<stamp.lowerBound]) }
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: " -_"))
        return t.isEmpty ? nil : t
    }

    /// What to say when the file names one model and the records another. Herdway does not resolve model
    /// aliases, so it reports the pair rather than declaring the file wrong.
    private static func modelNote(agreement: SwitchRecord.Agreement, file: String, configured: String?, effective: String?) -> String? {
        guard agreement == .notComparable, let configured, let effective else { return nil }
        return "\(FS.abbreviate(file)) asks for \(configured); the records were produced by \(effective). "
            + "A name in a settings file is resolved by the agent at start-up, and its own picker can override it, so Herdway shows both rather than calling either one wrong."
    }

    /// The largest single result a tool returned, across every indexed record of an agent.
    private static func largestResult(agent: AgentKind, sessions: [SessionRecord], matching: (String) -> Bool) -> (tool: String, chars: Int)? {
        var best: (String, Int)? = nil
        for s in sessions where s.agent == agent {
            // Ties go to the name. `toolResultMaxChars` is a dictionary, and two tools both cut at the cap were
            // named in whatever order the process's hash seed gave them — and the MCP row prices by the tool named.
            for (tool, chars) in s.toolResultMaxChars where matching(tool) {
                if chars > (best?.1 ?? 0) || (chars == best?.1 && tool < (best?.0 ?? "")) { best = (tool, chars) }
            }
        }
        return best.map { (tool: $0.0, chars: $0.1) }
    }

    /// The mode a session starts in, as configured, beside how the sessions actually ran (RECORD_PLAN T90). Claude Code
    /// writes the mode on its `permission-mode` records and on each prompt; a session started with
    /// `--dangerously-skip-permissions`, or switched with Shift+Tab, runs in a mode no file sets. Only the user files are
    /// read for the configured side: Claude Code ignores a `defaultMode: bypassPermissions` that a project's or a local
    /// settings file sets (2.1.294).
    static func permissionModeRow(claude: ClaudeConfig, records: [SessionRecord], now: Date = Date()) -> SwitchRecord {
        let modes = BypassedSessions.build(records, now: now)
        let configuredMode = DoctorEngine.claudeDefaultMode(claude)
        let ranMost = modes.sessionsByMode.max { ($0.value, $1.key) < ($1.value, $0.key) }
        return SwitchRecord(
            agent: .claude, key: "permissions.defaultMode", title: "Permission mode",
            effect: "Whether Claude Code asks before it runs a tool: default, acceptEdits, plan, auto or bypassPermissions.",
            configured: configuredMode?.mode, configuredDefault: "default",
            sourceFile: configuredMode?.file ?? claude.userSettingsPath,
            effective: RecordCopy.modesEffectiveDetail(modes),
            effectiveSource: modes.sessionsWithMode > 0 ? "the `permissionMode` Claude Code writes on its records" : nil,
            effectiveGap: modes.sessionsWithMode == 0 ? "No Claude Code session in the last \(BypassedSessions.days) days records a mode." : nil,
            agreement: ranMost.map { ($0.key == (configuredMode?.mode ?? "default")) ? .agrees : .disagrees } ?? .notComparable,
            note: ranMost.flatMap { most in
                most.key == (configuredMode?.mode ?? "default") ? nil
                    : "Most sessions ran in \(most.key), which no settings file Herdway reads sets: it comes from how the session was started or switched. Herdway reports the difference and changes neither."
            })
    }

    static func build(inventory: Inventory, sessions: SessionIndex, bench: [String: MCPBenchResult],
                      forecasts: [String: ContextForecast], claude: ClaudeConfig, codex: CodexConfig,
                      environment: [String: String]) -> [SwitchRecord] {
        var out: [SwitchRecord] = []
        let records = sessions.sessions

        // ---- Claude Code ----
        if inventory.agentStatus(.claude)?.isInstalled == true || sessions.coverage[.claude] != nil {
            let effort = EffortUsage.measure(agent: .claude, sessions: records)
            // The level the model in force is actually pinned to, where `modelSettings` pins one: a file that
            // sets effort only per model is not "unset", and comparing the records with a global that is not
            // there reported a disagreement the file never had.
            // From the sessions a person started, the population `effort.dominant` is taken over. Across every
            // record, spawned Explore runs on Haiku — whose `turns` are request counts — could make Haiku the model
            // "in force", and the row then compared the sessions' level with Haiku's pin and called them apart.
            let effectiveModelKey = effectiveModel(agent: .claude, sessions: records.filter { !$0.isChild })?.raw
            let pinnedForModel = effectiveModelKey.flatMap { key in
                claude.modelEffortLevels.first { normalisedModel($0.key) == normalisedModel(key) }?.value
            }
            let configuredForComparison = pinnedForModel ?? claude.effortLevel
            var configuredEffort = claude.effortLevel
            if !claude.modelEffortLevels.isEmpty {
                let perModel = claude.modelEffortLevels.sorted { $0.key < $1.key }.map { "\(Pricing.displayName($0.key)) \($0.value)" }.joined(separator: ", ")
                configuredEffort = (configuredEffort.map { "\($0) globally" } ?? "unset globally") + " · " + perModel
            }
            out.append(SwitchRecord(
                agent: .claude, key: "effortLevel", title: "Reasoning effort",
                effect: "How much the model thinks before it answers. Reasoning is 38% of output tokens where Claude Code counts it, and effort is the only switch on it.",
                configured: configuredEffort, configuredDefault: nil, sourceFile: claude.settingFile(claude.effortLevel != nil ? "effortLevel" : "modelSettings"),
                effective: effort.summary,
                effectiveSource: effort.summary == nil ? nil : "the `effort` field Claude Code writes on every assistant record",
                effectiveGap: effort.summary == nil
                    ? (effort.sessions.gap(noun: "sessions").map { "\($0)." } ?? "No indexed Claude session records a level; Claude Code began writing `effort` in a later build.")
                    : nil,
                agreement: agreement(configured: configuredForComparison, effective: effort.dominant?.level),
                note: {
                    guard let d = effort.dominant, let c = configuredForComparison, d.level != c else { return nil }
                    let pin = pinnedForModel != nil ? " for \(Pricing.displayName(effectiveModelKey ?? ""))" : ""
                    // The file the compared value actually came from, which may be `settings.local.json`.
                    let file = FS.abbreviate(claude.settingFile(pinnedForModel != nil ? "modelSettings" : "effortLevel"))
                    return "Your sessions ran at \(d.level) while \(file) says \(c)\(pin). The level is set in the CLI (`/model`) and stored somewhere Herdway does not read; the transcript is the record. Herdway reports the difference and changes neither."
                }()))

            // The sessions a person started, as the effort row above takes them: a spawned Explore run's `turns` count
            // its requests, and twenty of them on Haiku outweighed ten Opus sessions — "haiku-4-5 on 86% of turns".
            let claudeModel = effectiveModel(agent: .claude, sessions: records.filter { !$0.isChild })
            let claudeModelAgreement = modelAgreement(configured: claude.model, effective: claudeModel?.raw)
            out.append(SwitchRecord(
                agent: .claude, key: "model", title: "Model",
                effect: "Which model answers, and therefore the price of every token and the size of the context window.",
                configured: claude.model, configuredDefault: nil, sourceFile: claude.settingFile("model"),
                effective: claudeModel.map { "\($0.name) on \($0.share) of turns" },
                effectiveSource: "the `model` on each assistant record",
                effectiveGap: claudeModel == nil ? "No indexed Claude session names a model." : nil,
                agreement: claudeModelAgreement,
                note: modelNote(agreement: claudeModelAgreement, file: claude.settingFile("model"), configured: claude.model, effective: claudeModel?.name)))

            // The retention that is actually in force, which may come from `settings.local.json` rather than
            // from the file this view holds — read under the home this config was built for, so a fixture's
            // row describes the fixture and not the machine the tests happen to run on.
            let retention = ClaudeConfig.retention(home: claude.home)
            let depth = sessions.coverage[.claude]?.storeDepthDays()
            out.append(SwitchRecord(
                agent: .claude, key: "cleanupPeriodDays", title: "Transcript retention",
                effect: "How long Claude Code keeps its own transcripts. It bounds every window Herdway can report for this agent.",
                configured: retention.isDefault ? nil : "\(retention.days) days", configuredDefault: "\(retention.days) days",
                sourceFile: retention.sourceFile,
                effective: depth.map { "\($0) days on disk" },
                effectiveSource: "the oldest transcript still in ~/.claude/projects",
                effectiveGap: depth == nil ? "No Claude transcripts on disk." : nil,
                // Deleting on a schedule means the store is at most the retention; it is younger whenever the
                // user simply has not run that far back, and that is not a disagreement. Written `$0 - 1 <= days` rather
                // than `$0 <= days + 1` because a file may say `cleanupPeriodDays: 9223372036854775807`, and `+ 1` traps.
                agreement: depth.map { $0 - 1 <= retention.days ? .agrees : .disagrees } ?? .notComparable,
                note: "Herdway changes this key only when you apply the Doctor's “Keep transcripts” fix, after a preview; Undo puts the file back. It cannot recover a transcript Claude Code has deleted.",
                agreementDetail: depth.map {
                    $0 - 1 <= retention.days
                        ? "The store is inside the retention the file sets: the oldest transcript is \(Format.count($0, "day")) old against \(retention.days). It is a bound, not a second reading of the same number — Claude Code deletes on a schedule, and a shallower store only means nothing older has been run."
                        : "The oldest transcript is \(Format.count($0, "day")) old, past the \(retention.days) the file sets, so the records and the file do not agree."
                }))

            let claudeForecast = Self.representativeForecast(forecasts, agent: .claude, projects: inventory.projects)
            out.append(SwitchRecord(
                agent: .claude, key: "skillListingBudgetFraction", title: "Skill listing budget",
                effect: "The share of the context window Claude Code allows the skill listing. Descriptions past it are dropped, and a dropped skill cannot be chosen.",
                // Value and file from the same resolution the rest of the app now uses, so the number in
                // this row and the budget the forecast applies cannot disagree about which file won.
                configured: claude.userDouble("skillListingBudgetFraction").map { Format.percent($0, digits: 1) },
                configuredDefault: Format.percent(0.01, digits: 1), sourceFile: claude.settingFile("skillListingBudgetFraction"),
                effective: claudeForecast.map { "\($0.skillListingChars.formatted()) chars of a \($0.skillListingBudgetChars.formatted())-char budget" + ($0.culledSkills.isEmpty ? "" : "; \($0.culledSkills.count) dropped") },
                effectiveSource: "the listing Herdway rebuilds the way Claude Code assembles it",
                effectiveGap: claudeForecast == nil ? "No Claude project has been forecast yet." : nil,
                agreement: .notComparable))

            out.append(contentsOf: outputCapSwitches(claude: claude, records: records, environment: environment, calibration: sessions.toolCalibration))

            out.append(permissionModeRow(claude: claude, records: records))

            out.append(fastModeRow(claude: claude, records: records))
        }

        // ---- Codex ----
        if inventory.agentStatus(.codex)?.isInstalled == true || sessions.coverage[.codex] != nil {
            let effort = EffortUsage.measure(agent: .codex, sessions: records)
            out.append(SwitchRecord(
                agent: .codex, key: "model_reasoning_effort", title: "Reasoning effort",
                effect: "How much the model thinks before it answers, for every Codex turn.",
                configured: codex.modelReasoningEffort, configuredDefault: nil, sourceFile: codex.configPath,
                effective: effort.summary,
                // Name the evidence actually behind the reading, not both sources every time.
                effectiveSource: effort.summary == nil ? nil
                    : (effort.sessions.dominantIsThreadWide
                       ? "`threads.reasoning_effort` in Codex's own state database — the level each thread was set to, for threads whose rollout Herdway did not read in full"
                       : "the `effort` on each `turn_context` record in the rollouts, and `threads.reasoning_effort` in Codex's own state database for threads whose rollout was not read in full"),
                effectiveGap: effort.summary == nil
                    ? (effort.sessions.gap(noun: "threads").map { "\($0)." } ?? "No indexed Codex thread records a level.")
                    : nil,
                agreement: agreement(configured: codex.modelReasoningEffort, effective: effort.dominant?.level),
                note: effort.dominant.flatMap { d in
                    codex.modelReasoningEffort.flatMap { c in
                        d.level == c ? nil : "Your threads ran at \(d.level) while \(FS.abbreviate(codex.configPath)) says \(c). Codex's own UI and per-thread settings override the file."
                    }
                }))

            let codexModel = effectiveModel(agent: .codex, sessions: records)
            let codexModelAgreement = modelAgreement(configured: codex.model, effective: codexModel?.raw)
            out.append(SwitchRecord(
                agent: .codex, key: "model", title: "Model",
                effect: "Which model answers, and therefore the price of every token.",
                configured: codex.model, configuredDefault: nil, sourceFile: codex.configPath,
                effective: codexModel.map { "\($0.name) on \($0.share) of turns" },
                effectiveSource: "the `model` on each `turn_context` record",
                effectiveGap: codexModel == nil ? "No indexed Codex thread names a model." : nil,
                agreement: codexModelAgreement,
                note: modelNote(agreement: codexModelAgreement, file: codex.configPath, configured: codex.model, effective: codexModel?.name)))

            let codexForecast = Self.representativeForecast(forecasts, agent: .codex, projects: inventory.projects)
            out.append(SwitchRecord(
                agent: .codex, key: "skills.max_context_tokens", title: "Skill listing budget",
                effect: "The budget Codex allows its skill list. Past it, descriptions are shortened evenly or whole skills are omitted.",
                configured: codex.skillsMaxContextTokens.map { "\($0.formatted()) tokens" }, configuredDefault: "2% of the context window",
                sourceFile: codex.configPath,
                effective: codexForecast.map { f in
                    let unit = f.skillListingUnit == "tokens" ? "tokens" : "chars"
                    return "\(f.skillListingChars.formatted()) \(unit) of \(f.skillListingBudgetChars.formatted()) (\(f.skillBudgetSource))"
                        + (f.culledSkills.isEmpty ? "" : "; \(f.culledSkills.count) omitted")
                },
                effectiveSource: "the listing Herdway rebuilds the way codex-rs allocates it",
                effectiveGap: codexForecast == nil ? "No Codex project has been forecast yet." : nil,
                agreement: .notComparable))
        }

        if let status = inventory.agentStatus(.antigravity), status.isInstalled {
            let config = AntigravityConfig(home: URL(fileURLWithPath: status.homePath))
            let settings = config.settings["userSettings"] as? [String: Any] ?? [:]
            let cliFile = config.home.deletingLastPathComponent().appending(path: "antigravity-cli/settings.json")
            let cli = JSONC.object(at: cliFile) ?? [:]
            let bypass = settings.string("permissionPreset") == "turbo" || settings.string("autoExecutionPolicy") == "always-proceed"
            for (key, title) in [("permissionPreset", "Permission preset"), ("autoExecutionPolicy", "Terminal execution"), ("enableTerminalSandbox", "Terminal sandbox"), ("nonWorkspaceFileAccessPolicy", "Access outside the workspace"), ("artifactReviewMode", "Artifact review"), ("useAiCredits", "AI credits"), ("browserJsExecutionPolicy", "Browser JavaScript")] {
                let value = settings[key] as? String ?? settings.bool(key).map { $0 ? "true" : "false" }
                let note = key == "enableTerminalSandbox" && bypass && settings.bool(key) == false ? "Automatic execution is configured with the terminal sandbox turned off." : nil
                out.append(SwitchRecord(agent: .antigravity, key: "userSettings." + key, title: title, effect: title + " for Antigravity sessions.",
                    configured: value, sourceFile: config.home.appending(path: "config.json").path, effectiveGap: "Session records do not report this setting.", note: note))
            }
            let model = effectiveModel(agent: .antigravity, sessions: records.filter { !$0.isChild && $0.hostSurface == .antigravityCLI })
            out.append(SwitchRecord(agent: .antigravity, key: "model", title: "agy model", effect: "Model selected in the command-line host.", configured: cli.string("model"), sourceFile: cliFile.path,
                effective: model?.raw, effectiveSource: model == nil ? nil : "model in agy request records", effectiveGap: model == nil ? "No indexed agy request names a model." : nil,
                agreement: modelAgreement(configured: cli.string("model"), effective: model?.raw)))
            out.append(SwitchRecord(agent: .antigravity, key: "trustedWorkspaces", title: "Trusted workspaces", effect: "Workspaces configured as trusted for agy.", configured: (cli["trustedWorkspaces"] as? [String]).map { String($0.count) }, sourceFile: cliFile.path, effectiveGap: "A conversation does not record its trust decision."))
            for (name, server) in config.mcpServers.sorted(by: { $0.key < $1.key }) {
                guard let timeout = server.double("timeoutSeconds"), timeout.isFinite, timeout >= 0 else { continue }
                let formatted = Int(exactly: timeout).map(String.init) ?? String(timeout)
                out.append(SwitchRecord(agent: .antigravity, key: "mcpServers." + name + ".timeoutSeconds", title: name + " timeout", effect: "Timeout declared in the MCP server definition.", configured: formatted + " s", sourceFile: config.mcpConfigFile.path, effectiveGap: "No measured timeout duration."))
            }
        }
        out.append(contentsOf: mcpTimeoutSwitches(inventory: inventory, bench: bench,
                                                  environment: environment, claude: claude))
        return out
    }

    /// The range Claude Code holds `bashOutputMaxChars` and `taskOutputMaxChars` to.
    static let outputCapRange = 4_000...128_000

    /// The cap Claude Code actually applies for a value `settings.json` holds, or nil when it applies none of
    /// the file's.
    ///
    /// The number in the file is not the cap. Claude Code 2.1.272 declares both keys `int().positive()` with
    /// `.catch(void 0)`, so zero or a negative is discarded and its default applies, and it clamps whatever is
    /// left — `HDt(e)` is `Math.min(Math.max(e, 4000), 128000)`, and it is what both the Bash reader and the
    /// TaskOutput reader call. The row compared results with the file's own number, so
    /// `bashOutputMaxChars: 500000` called results arriving at 128,000 characters "not binding", and a value
    /// of 1,000 called a 2,000-character result truncated by a cap that was really 4,000.
    static func outputCapInForce(_ configured: Int?) -> Int? {
        guard let configured, configured > 0 else { return nil }
        return min(max(configured, outputCapRange.lowerBound), outputCapRange.upperBound)
    }

    /// The caps on how much a tool result may put into the context, against the largest result the records
    /// actually carry. A cap that nothing has ever reached is not shaping anything, and saying so is the
    /// point: round 2 named these switches without ever asking whether they were binding.
    private static func outputCapSwitches(claude: ClaudeConfig, records: [SessionRecord],
                                          environment: [String: String], calibration: ToolTokenCalibration) -> [SwitchRecord] {
        var out: [SwitchRecord] = []
        func cap(_ key: String, _ title: String, _ effect: String, configured: Int?, tools: @escaping (String) -> Bool) -> SwitchRecord {
            let largest = largestResult(agent: .claude, sessions: records, matching: tools)
            let inForce = outputCapInForce(configured)
            return SwitchRecord(
                agent: .claude, key: key, title: title, effect: effect,
                // What the file says, and what Claude Code makes of it where the two differ.
                configured: configured.map { value in
                    guard let inForce else { return "\(value.formatted()) chars (not a positive whole number; Claude Code ignores it)" }
                    return inForce == value ? "\(value.formatted()) chars" : "\(value.formatted()) chars (Claude Code clamps it to \(inForce.formatted()))"
                },
                configuredDefault: nil,
                sourceFile: claude.settingFile(key),
                effective: largest.map { "largest result received: \($0.chars.formatted()) chars (\($0.tool))" },
                effectiveSource: "every `tool_result` block in the indexed transcripts",
                effectiveGap: largest == nil ? "No result of this kind is indexed." : nil,
                agreement: .notComparable,
                note: {
                    // With a cap set, the largest result says whether it binds. With none set, Claude Code
                    // still applies one and Herdway does not know its value: say that rather than infer a
                    // number from where the results happen to stop. On this Mac the largest Bash result is
                    // 29,889 chars, and reading it as a 30,000 cap would have been a guess — the transcript
                    // it came from ends at a file's last line, not at a truncation.
                    guard let inForce else {
                        guard largest != nil else { return nil }
                        return (configured == nil ? "Nothing sets this, so Claude Code's own default applies."
                                                  : "Claude Code discards a value that is not a positive whole number, so its own default applies.")
                            + " Herdway does not know its value and cannot tell from the results alone whether it is truncating."
                    }
                    guard let largest else { return nil }
                    return largest.chars >= inForce - inForce / 20
                        ? "Results are arriving at the cap, so it is truncating output."
                        : "Nothing has come within 5% of the cap, so it is not binding on this Mac."
                }())
        }
        out.append(cap("bashOutputMaxChars", "Bash output cap",
                       "How much of a shell command's output reaches the model. Everything past it is dropped before the request.",
                       configured: claude.bashOutputMaxChars, tools: { $0 == "Bash" || $0 == "BashOutput" }))
        out.append(cap("taskOutputMaxChars", "Sub-agent output cap",
                       "How much of a spawned agent's report reaches the session that spawned it.",
                       configured: claude.taskOutputMaxChars, tools: { $0 == "Agent" || $0 == "Task" || $0 == "TaskOutput" }))

        // MAX_MCP_OUTPUT_TOKENS is an environment variable, and Claude Code's own `env` block is the place it
        // is usually set — so both are read, nearer scope first, and the row says which one carried it.
        let fromSettings = claude.envOverrides["MAX_MCP_OUTPUT_TOKENS"]
        let fromLogin = environment["MAX_MCP_OUTPUT_TOKENS"]
        let largestMCP = largestResult(agent: .claude, sessions: records, matching: { $0.hasPrefix("mcp__") })
        out.append(SwitchRecord(
            agent: .claude, key: "MAX_MCP_OUTPUT_TOKENS", title: "MCP output cap",
            effect: "How many tokens one MCP tool result may add to the context before Claude Code truncates it.",
            configured: (fromSettings ?? fromLogin).map { "\($0) tokens" }, configuredDefault: nil,
            sourceFile: fromSettings != nil ? claude.settingFile("env") : nil,
            effective: largestMCP.map { l in
                let tokens = calibration.tokens(chars: l.chars, results: 1, tool: l.tool)
                return "largest MCP result received: ≈\(Format.tokens(tokens)) tokens (\(l.chars.formatted()) chars, \(l.tool))"
            },
            effectiveSource: "the largest `tool_result` from an MCP tool, at the ratio measured from your own transcripts",
            effectiveGap: largestMCP == nil ? "No MCP tool result is indexed." : nil,
            agreement: .notComparable,
            note: fromSettings == nil && fromLogin == nil
                ? "Not set in settings.json or in your login shell, so Claude Code's own default applies."
                : (fromSettings == nil ? "Set in your login shell, not in settings.json — a session started from a GUI launcher may not see it." : nil)))
        return out
    }

    /// One row per enabled MCP server whose start-up Herdway has both a timeout for and a measured time.
    ///
    /// This is the pair the Doctor's slow-start finding used to ignore: it compared every server against a
    /// fixed 10 s while `config.toml` on this Mac sets `startup_timeout_sec = 120` for one of them.
    ///
    /// Only agents that publish the switch get a row: keying a Cursor or Antigravity server on Codex's
    /// `startup_timeout_sec` and pointing at that agent's own config file would name a pair the agent never
    /// reads, which is the opposite of "each switch names its file". Disabled servers get no row either —
    /// the sentence this row carries is about a cold start paid at every session start, and a disabled server
    /// pays none.
    private static func mcpTimeoutSwitches(inventory: Inventory, bench: [String: MCPBenchResult],
                                           environment: [String: String], claude: ClaudeConfig) -> [SwitchRecord] {
        var out: [SwitchRecord] = []
        let claudeEnvSource = claude.settingFile("env")
        for s in inventory.mcpServers.sorted(by: { $0.name < $1.name }) where s.enabled {
            // Through the rule every other reader of a bench result takes (`CapabilityResolver.benchResult`): one three
            // days old, or one measured before the server's command changed, is not this server's start-up time. Read
            // raw, it named a timeout the server "exceeds" beside a Doctor that said it had not been measured.
            let measured = CapabilityResolver.benchResult(bench[s.id], for: s, requiresFingerprint: inventory.capabilityPolicies != nil)
                .flatMap { $0.ok ? $0 : nil }
            let timeout = MCPStartupTimeout(server: s, environment: environment,
                                            claudeEnvOverrides: claude.envOverrides, claudeEnvSource: claudeEnvSource,
                                            version: inventory.agentStatus(s.agent)?.version)
            guard let key = timeout.key, timeout.seconds != nil else { continue }
            // A row for a value its config file sets (including Claude's `settings.json` `env` block), or for a measured start.
            guard (timeout.isConfigured && !timeout.configuredFromEnvironment) || measured != nil else { continue }
            let overLimit = measured.map { m in timeout.seconds.map { m.initializeMs > $0 * 1000 } ?? false } ?? false
            // The scope, where there is one to name, so two servers of one agent that share a name are two
            // legible rows rather than two identical ones.
            let scope = s.projectPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? s.pluginId
            out.append(SwitchRecord(
                agent: s.agent, key: "\(key) · \(s.name)",
                title: "MCP start-up timeout — \(s.name)" + (scope.map { " (\($0))" } ?? ""),
                effect: "How long \(s.agent.shortName) waits for this server before giving up. Its cold start is paid at every session start either way.",
                configured: timeout.configured.map { "\($0.clampedInt) s" }, configuredDefault: timeout.defaultSeconds.map { "\($0.clampedInt) s" },
                // The file the number came from, and nothing when it came from the environment or when the
                // agent's own default applies — pointing at the server's config for a value that file cannot
                // set is the same defect as naming the wrong key.
                sourceFile: timeout.configuredSource,
                effective: measured.map { "starts in \(Format.millis($0.initializeMs))" },
                effectiveSource: "Herdway's own bench of this server",
                effectiveGap: measured == nil ? "Not benched, or the last bench failed." : nil,
                // A cold start over the limit is not the file and the records disagreeing about a value —
                // it is a measurement against a threshold — and calling it `.disagrees` put it in the
                // sidebar badge and in the "N switches differ from the files that set them" headline.
                agreement: .notComparable,
                note: {
                    var parts: [String] = []
                    if overLimit { parts.append("Its start-up exceeds \(timeout.description), so \(s.agent.shortName) gives up on it before it is ready.") }
                    if timeout.configuredFromEnvironment {
                        parts.append("`MCP_TIMEOUT` is an environment variable, not a settings key; a session started from a GUI launcher may not see it.")
                    } else if !timeout.isConfigured {
                        parts.append("Nothing sets a timeout for this server, so \(s.agent.shortName)'s own default applies.")
                    }
                    return parts.isEmpty ? nil : parts.joined(separator: " ")
                }(),
                // `MCPServerRecord.id` already carries the scope, project and source file that separate two
                // servers of one name; the row borrows it rather than inventing a second identity.
                rowID: "\(s.agent.rawValue)|mcp-startup|\(s.id)"))
        }
        return out
    }

    /// The forecast a skill-listing row describes: one project's, and the same project every time.
    ///
    /// It used to be `forecasts.values.first { … }`. Swift seeds its dictionary hashing per process, so the
    /// row described whichever project the hash happened to put first — a different one on each launch with
    /// no change in the data, and the listing size does differ between projects because a project can carry
    /// skills and commands of its own.
    ///
    /// The project preferred here is the one the Skills header already describes (`AppModel.mostRecentForecast`:
    /// the most recently used project that still exists), so the two surfaces cannot print different sizes for
    /// the same listing. With no project list to hand the lowest path decides, which is arbitrary but fixed.
    static func representativeForecast(_ forecasts: [String: ContextForecast], agent: AgentKind,
                                       projects: [ProjectRecord] = []) -> ContextForecast? {
        let eligible = forecasts.values.filter { $0.agent == agent && $0.skillListingBudgetChars > 0 }
        if let lead = projects.first(where: { $0.exists && !$0.isTemporary }),
           let f = eligible.first(where: { $0.projectPath == lead.path }) { return f }
        return eligible.min { $0.projectPath < $1.projectPath }
    }

    private static func agreement(configured: String?, effective: String?) -> SwitchRecord.Agreement {
        guard let configured, let effective else { return .notComparable }
        return configured.caseInsensitiveCompare(effective) == .orderedSame ? .agrees : .disagrees
    }
}

/// The start-up timeout a server is actually measured against, and where that number came from.
///
/// Two agents publish one and they are not the same switch. Codex applies a 30 s default per server and lets
/// `startup_timeout_sec` (or `startup_timeout_ms`) in `config.toml` or a plugin's `.mcp.json` replace it.
/// Claude Code applies 30 s to every server and takes `MCP_TIMEOUT`, in **milliseconds**, from the
/// environment — which for Claude Code usually means the `env` block of `settings.json` rather than a login
/// shell — and nothing else: 2.1.272 has no per-server key (`Oc()` reads the variable and falls back to
/// 30000). Every other agent publishes no such switch, and for those there is no timeout to compare a cold
/// start with, only the cost of paying it at every session start, which is a different sentence and a
/// different severity.
///
/// Codex's default was 10 s until openai/codex#16080 (2026-03-28, "Increase MCP startup timeout") made it 30.
/// Herdway was verified against 0.148.0, months later, and still said "exceeds Codex's own 10 s default, so
/// Codex gives up" — a high-severity finding — about any server starting in 10 to 30 s, and offered to write
/// a `startup_timeout_sec` equal to the default already in force. Claude Code's branch, for its part, let a
/// `.mcp.json` server's own `startup_timeout_sec` replace `MCP_TIMEOUT`: a 45 s start under a value of 60 read
/// "within the 60 s limit" while Claude Code gave up at 30.
///
/// The old finding compared every server with a fixed 10 s: it told a Claude Code user their server had
/// exceeded Codex's timeout, and told the owner of this Mac's `node_repl` — which sets
/// `startup_timeout_sec = 120` — the same thing about a 15 s start.
struct MCPStartupTimeout: Sendable {
    /// The key that carried the value in force, or — when nothing is configured — the key that would set it:
    /// `startup_timeout_sec` for Codex, `MCP_TIMEOUT` for Claude Code.
    let key: String?
    let configured: Double?
    /// The file that carried it, or nil when it came from the environment rather than a file.
    let configuredSource: String?
    /// True when the value came from an environment variable, which may reach a terminal session and not a
    /// GUI launcher — the same caveat the `MAX_MCP_OUTPUT_TOKENS` row carries.
    let configuredFromEnvironment: Bool
    let defaultSeconds: Double?
    private let agent: AgentKind

    /// The timeout an agent applies when nothing configures one, or nil for an agent that publishes no such
    /// switch at all.
    ///
    /// A static so the scanner can judge a configured value against the right agent's default while it is
    /// still building the record this type takes. `MCPScanner.record` used to compare every agent's
    /// `startup_timeout_sec` with a literal 10 and tell a Claude Code user their value was "below Codex's
    /// 10 s default" — the same wrong comparison the slow-start finding was given this type to stop making.
    static func defaultSeconds(for agent: AgentKind, version: String? = nil) -> Double? {
        switch agent {
        case .codex: version.map { VerifiedVersions.compare($0, "0.118.0") == .orderedAscending ? 10 : 30 } ?? 30
        case .claude: 30
        // Antigravity's `mcp_config.json` takes a `timeoutSeconds` (`McpServerSpec.timeout_seconds`), but nothing it
        // publishes says what it times or what it defaults to, so it gets no claim.
        case .cursor, .antigravity, .opencode, .copilot: nil
        }
    }

    /// `environment` is the login-shell environment; `claudeEnvOverrides` / `claudeEnvSource` carry Claude Code's
    /// `settings.json` `env` block separately so a settings-configured `MCP_TIMEOUT` retains its source file and
    /// is not misclassified as a shell-only variable.
    init(server: MCPServerRecord, environment: [String: String] = [:],
         claudeEnvOverrides: [String: String] = [:], claudeEnvSource: String? = nil,
         version: String? = nil) {
        agent = server.agent
        defaultSeconds = Self.defaultSeconds(for: server.agent, version: version)
        switch server.agent {
        case .codex:
            key = "startup_timeout_sec"
            configured = server.startupTimeoutSec
            configuredSource = server.startupTimeoutSec != nil ? server.sourceFile : nil
            configuredFromEnvironment = false
        case .claude:
            // `MCP_TIMEOUT` from Claude settings `env`, else the login-shell environment, in ms, then Claude Code's
            // own default. A `startup_timeout_sec` written into a `.mcp.json` server is not consulted.
            if let ms = claudeEnvOverrides["MCP_TIMEOUT"].flatMap(Double.init), ms > 0 {
                key = "MCP_TIMEOUT"
                configured = ms / 1000
                configuredSource = claudeEnvSource
                configuredFromEnvironment = false
            } else if let ms = environment["MCP_TIMEOUT"].flatMap(Double.init), ms > 0 {
                key = "MCP_TIMEOUT"
                configured = ms / 1000
                configuredSource = nil
                configuredFromEnvironment = true
            } else {
                key = "MCP_TIMEOUT"
                configured = nil
                configuredSource = nil
                configuredFromEnvironment = false
            }
        default:
            key = nil
            configured = server.startupTimeoutSec
            configuredSource = server.startupTimeoutSec != nil ? server.sourceFile : nil
            configuredFromEnvironment = false
        }
    }

    /// The limit in force, or nil when this agent has none.
    var seconds: Double? { configured ?? defaultSeconds }
    var isConfigured: Bool { configured != nil }

    /// A noun phrase that reads correctly after "exceeds" or "is within", article included — the call sites
    /// used to prefix "the" and produced "the Codex's default 10 s startup timeout".
    var description: String {
        guard let seconds else { return "no start-up timeout this agent publishes" }
        if isConfigured {
            return "the \(seconds.clampedInt) s `\(key ?? "startup timeout")` your \(configuredFromEnvironment ? "environment" : "config") sets"
        }
        return agent == .claude
            ? "Claude Code's own 30 s default (`MCP_TIMEOUT`, in ms, overrides it)"
            : "\(agent.shortName)'s own \(seconds.clampedInt) s default start-up timeout"
    }
}
