import Foundation

/// Turns inventory, sessions, forecasts, bench results and disk usage into ranked, actionable findings.
actor DoctorEngine {
    /// Startup context that costs real money on every turn regardless of window size: above this many measured tokens Herdway names the contributor.
    static let heavyStartupTokens = 25_000

    // What counts as the same large file being read again and again.
    //
    // Swept over this Mac's 345 top-level Claude transcripts: at 200,000 characters the list is 8 files and
    // ≈1.06M tokens; at 100,000 it is 36 files, which is a list nobody reads to the end. The characters are
    // the binding threshold here — the same 8 files clear it at any read floor from 1 to 5 — and the other
    // two are what keep a single enormous one-off read out of a finding about repetition.
    static let rereadMinimumReads = 3
    static let rereadMinimumChars = 200_000
    static let rereadMinimumSessions = 2

    /// `environment` is the variables a Claude Code session would see — its own `env` block first, then the
    /// login shell. `MCP_TIMEOUT` is read from it, so a fixture can pin the timeout a server is judged
    /// against instead of inheriting the developer's shell.
    ///
    /// `autoBench` is whether Herdway may start servers on its own (`AppModel.mayBenchOnItsOwn`). An unmeasured
    /// server's card said "Herdway benches stdio servers automatically after each scan" whether or not it did, so
    /// with the automatic bench off it told a person to wait for a run that was never coming.
    ///
    /// `offerPromptRules` is T93's stop rule; nil reads `PromptRule.offerKey` from the defaults.
    func diagnose(inventory inv: Inventory, sessions: SessionIndex, forecasts: [String: ContextForecast], bench: [String: MCPBenchResult], disk: DiskReport,
                  runtime: RuntimeSnapshot = RuntimeSnapshot(), latency: [String: LatencyBreakdown] = [:], quota: QuotaSnapshot = QuotaSnapshot(),
                  environment: [String: String]? = nil, autoBench: Bool = true, offerPromptRules: Bool? = nil,
                  stoppedWithEdits: [StoppedWithEdits] = [],
                  memoryClient: ProjectMemoryClient = ProjectMemoryClient(),
                  workNoteRunner: WorkNoteRunner? = nil) async -> [DoctorFinding] {
        var out: [DoctorFinding] = []
        out += FileEditCoverage.findings(sessions.sessions)
        let claude = ClaudeConfig(), codex = CodexConfig()
        let environment = environment ?? claude.envOverrides.merging(LoginEnvironment.shared.environment) { mine, _ in mine }
        func add(_ id: String, _ sev: FindingSeverity, _ cat: FindingCategory, _ agent: AgentKind?, _ title: String, _ detail: String, evidence: [String] = [], paths: [String] = [], fixes: [FixAction] = [], reclaim: Int64? = nil, metrics: [FixMetric] = [], cause: String? = nil, causeTitle: String? = nil, limitation: FindingLimitation? = nil) {
            out.append(DoctorFinding(id: id, severity: sev, category: cat, agent: agent, title: title, detail: detail, evidence: evidence, paths: paths, fixes: fixes, reclaimBytes: reclaim, metrics: metrics, cause: cause, causeTitle: causeTitle, limitation: limitation))
        }
        let reveal = { (p: String) in FixAction(label: "Reveal in Finder", kind: .reveal(path: p)) }
        let open = { (p: String) in FixAction(label: "Open in editor", kind: .openInEditor(path: p)) }

        if let missing = try? await memoryClient.deliveryDiagnostics(records: sessions.sessions) {
            for item in missing {
                add("memory.delivery." + Self.stableID(item.path + item.status.id), .medium, .config, nil,
                    "Project Memory did not reach \(item.status.surface.title)",
                    "Project Memory is on for \(item.project) but did not reach \(item.status.count) \(item.status.surface.title) sessions there. Check Connect agents — this agent may not be connected yet — then restart the agent, and for Codex Desktop verify the session's project folder.", paths: [item.path])
            }
        }
        if let missing = try? await memoryClient.workNoteDiagnostics(records: sessions.sessions, runner: workNoteRunner) {
            for item in missing {
                switch item.reason {
                case .noneWritten:
                    add("memory.worknotes." + Self.stableID(item.path), .medium, .config, nil,
                        "No work notes have been written in " + item.project,
                        "Work notes have been on for at least 24 hours and three eligible sessions ended here. Check that Herdway was running and review Work notes in Memory settings.", paths: [item.path])
                case .writeFailures(let count, let error):
                    let detailSuffix = error.map { raw -> String in
                        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return "." }
                        return trimmed.hasSuffix(".") ? ": \(trimmed)" : ": \(trimmed)."
                    } ?? "."
                    add("memory.worknotes." + Self.stableID(item.path), .medium, .config, nil,
                        "Work notes could not be written in " + item.project,
                        "Herdway failed to save work notes in \(item.project) \(count) times in a row\(detailSuffix) Review Work notes in Memory settings.", paths: [item.path])
                }
            }
        }
        // ---- Configuration errors ----
        var failedCapabilitySources = Set<String>()
        for layer in inv.capabilityIssues(context: .all) {
            let id = "capability.source.\(layer.agent.rawValue).\(Self.stableID(layer.sourceFile))"
            guard failedCapabilitySources.insert(id).inserted else { continue }
            add(id, .info, .config, layer.agent,
                "Capability configuration needs inspection", layer.issue ?? "Configuration discovery is incomplete.",
                paths: [layer.sourceFile], fixes: [open(layer.sourceFile)])
        }
        // Keyed by what the warning says, not by where it happened to land. The index was the id, so a Codex
        // config that started parsing again renamed every warning behind it: `config.warning.0` went on
        // existing while naming a different file, and a finding id is what the ledger stores, what the
        // triage breaks ties on, and what the card's own state follows across a rescan.
        for w in inv.warnings { add("config.warning.\(Self.stableID(w))", .high, .config, nil, "Configuration file problem", w) }

        // ---- A store Herdway could not read ----
        //
        // First, and high, because it is the only finding that says something about every other number on the
        // screen. Measured on this Mac on 2026-09-20: with Codex's `state_5.sqlite` unread, its sessions kept
        // no model and so could not be priced, and 92 % of them kept no project — $1,980 of Codex spend
        // against the $16,255 the same files hold, and an Overview sentence that named the largest spender
        // as "/". None of it was marked. The fix is the user's to make (quit the agent, rescan), so this is a
        // review finding with no button: Herdway does not touch another program's database.
        for agent in AgentKind.allCases.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let cov = sessions.coverage[agent], cov.storeUnreadable, let note = cov.note else { continue }
            let consequence = agent == .cursor
                ? " Until a successful rescan, Cursor conversation and per-project totals may be incomplete or stale."
                : " Until it can be, every \(agent.displayName) number here — sessions, tokens, cost, quota attribution and per-project totals — is taken from what the transcripts alone carry."
            let source = agent == .cursor ? "read from available stores or kept from a previous scan" : "built without it"
            add("sessions.store.unreadable.\(agent.rawValue)", .high, .config, agent,
                "\(agent.displayName)'s own session index could not be read",
                note + consequence,
                evidence: ["\(cov.filesIndexed.formatted()) \(agent.displayName) record\(cov.filesIndexed == 1 ? "" : "s") \(source)"],
                limitation: .vendorFormat)
        }
        for agent in AgentKind.allCases.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let cov = sessions.coverage[agent], cov.storeWindowMismatch == true,
                  let note = cov.note else { continue }
            add("sessions.store.window-mismatch.\(agent.rawValue)", .high, .config, agent,
                "\(agent.displayName)'s database and rollout dates disagree",
                note + " Session totals and per-project attribution may be incomplete or include older work.",
                limitation: .vendorFormat)
        }
        for agent in AgentKind.allCases.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let cov = sessions.coverage[agent], cov.sourceListingIncomplete == true,
                  let note = cov.note else { continue }
            add("sessions.source.listing-incomplete.\(agent.rawValue)", .high, .config, agent,
                "\(agent.displayName) transcript folders could not all be listed", note)
        }
        for agent in AgentKind.allCases.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let cov = sessions.coverage[agent], cov.sourceReadIncomplete == true,
                  cov.sourceListingIncomplete != true,
                  let note = cov.note else { continue }
            add("sessions.source.read-incomplete.\(agent.rawValue)", .high, .config, agent,
                "\(agent.displayName) transcript files could not all be read", note)
        }
        // A cached record the audit found no longer matching its unchanged source (Q22). Already repaired by
        // the time this is read — so not high, and no button — but it is the one event that changes a number
        // with nothing on disk having moved, and it says the cache was wrong before this scan. An agent-wide
        // re-read ranks above a single repair: every number shown for that agent before it may have been wrong.
        for agent in AgentKind.allCases.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let audit = sessions.coverage[agent]?.audit, audit.repaired > 0 else { continue }
            let fields = Format.list(audit.differed)
            let rotation = sessions.audit.periodScans.map { " The rest of the cache is re-read on a rotation: every cached record within \(Format.count($0, "scan"))." } ?? ""
            if audit.rereadAll {
                add("sessions.cache.audit.\(agent.rawValue)", .medium, .config, agent,
                    "\(agent.displayName)'s session cache failed its audit and was read again",
                    "\(Format.count(audit.repaired, "cached \(agent.displayName) record")) no longer matched \(audit.repaired == 1 ? "its" : "their") unchanged source (\(fields)), so every cached \(agent.displayName) record — \(audit.checked.formatted()) — was read again on this scan and the differing ones rebuilt. Totals shown for \(agent.displayName) before this scan may have been wrong.",
                    evidence: ["\(audit.repaired.formatted()) of \(audit.checked.formatted()) re-read records differed"])
            } else {
                add("sessions.cache.audit.\(agent.rawValue)", .low, .config, agent,
                    "\(Format.count(audit.repaired, "cached \(agent.displayName) session")) no longer matched \(audit.repaired == 1 ? "its" : "their") source",
                    "The cache audit read \(audit.checked.formatted()) cached \(agent.displayName) record\(audit.checked == 1 ? "" : "s") again; \(audit.repaired.formatted()) differed from what \(audit.repaired == 1 ? "its" : "their") unchanged source produces now (\(fields)) and \(audit.repaired == 1 ? "was" : "were") rebuilt." + rotation,
                    evidence: ["\(audit.repaired.formatted()) of \(audit.checked.formatted()) re-read records differed"])
            }
        }

        // ---- Context budget ----
        var culledReported = Set<String>()
        for f in forecasts.values.sorted(by: { $0.projectPath < $1.projectPath }) {
            if f.agent == .claude, !f.culledSkills.isEmpty {
                let key = f.culledSkills.sorted().joined(separator: ",")
                if culledReported.insert(key).inserted {
                    // With `SLASH_COMMAND_TOOL_CHAR_BUDGET` set, Claude Code takes that number and never looks at the
                    // fraction — the card's own text names the variable — so "Raise budget to 2%" wrote a setting
                    // nothing would read: a button that changes nothing, in the slot the Doctor marks as the place to
                    // start. Fixes derive from the value in force, and here none of the fraction's is.
                    let budgetIsOverridden = ClaudeSkillListing.budgetOverride(claude.envOverrides["SLASH_COMMAND_TOOL_CHAR_BUDGET"]) != nil
                    add("context.culled.\(Self.stableID(key))", .high, .context, .claude, f.skillUsageOrderUncertain == true ? "Skill descriptions may be dropped; usage order is uncertain" : "\(f.culledSkills.count) skill descriptions are silently dropped",
                        "Claude Code keeps skill descriptions within \(f.skillBudgetSource.isEmpty ? "\(Format.settingPercent(claude.skillListingBudgetFraction)) of the context window" : f.skillBudgetSource) (\(f.skillListingBudgetChars.formatted()) chars). Your listing is \(f.skillListingChars.formatted()) chars, so skills are listed by name alone — the most used keep their descriptions first, and a long one can lose its place to a shorter one — which can reduce automatic discovery (first seen in \(FS.abbreviate(f.projectPath))).",
                        evidence: f.culledSkills.map { (f.skillUsageOrderUncertain == true ? "Estimated with unassigned usage order: " : "Dropped: ") + $0 },
                        // The file the fraction above was read from. `userSetting(_:)` takes
                        // `settings.local.json` over `settings.json`, so writing the shared file while the
                        // local one held the key raised a number nothing would ever read; `settingFile(_:)`
                        // is the resolution the Switches row already points at, and `ClaudeSettingsEditor.set`
                        // holds the same rule for every other caller of this fix kind.
                        //
                        // The steps are the ones above the fraction in force. They were a fixed 2 % and 4 %, so a
                        // budget already at 2 % was offered "Raise budget to 2%" — a button that changes nothing,
                        // in the slot the Doctor marks as the place to start.
                        fixes: (budgetIsOverridden ? [] : Self.listingBudgetSteps(above: claude.skillListingBudgetFraction)).map { step in
                            FixAction(label: "Raise budget to \(Format.percent(step))",
                                      kind: .claudeSetting(file: claude.settingFile("skillListingBudgetFraction"), key: "skillListingBudgetFraction", jsonValue: Self.jsonNumber(step)))
                        },
                        metrics: [FixMetric(kind: .culledSkills, label: "Descriptions dropped", forecastKey: f.key),
                                  FixMetric(kind: .skillListing, label: "Skill listing", forecastKey: f.key)])
                }
            }
            if f.agent == .codex, f.skillListingBudgetChars > 0, f.skillListingChars > f.skillListingBudgetChars, culledReported.insert("codex-budget").inserted {
                let n = f.items.filter { $0.category == .skills }.count
                let omitted = f.culledSkills.count, shortened = f.truncatedSkillDescriptions.count
                let effect = omitted > 0 ? "\(omitted) skills are omitted from the list entirely (Codex keeps system, admin and repo skills first)"
                    : "every description is shortened evenly, so \(shortened) skills lose part of their trigger text"
                // Codex caps `skills.max_context_tokens` at 10,000, and reads it only from 0.149.0 on; offered to an
                // older build it is a line in config.toml that changes nothing. See `codexSkillsMaxContextTokensSince`.
                let wanted = min(ContextForecaster.codexMaxConfiguredSkillTokens, ((f.skillListingUnit == "tokens" ? f.skillListingChars : f.skillListingChars / 4) * 11 / 10 + 499) / 500 * 500)
                let version = ContextForecaster.codexSessionVersion(sessions: sessions.sessions, installed: inv.agentStatus(.codex)?.version)
                let supportsKey = ContextForecaster.codexReadsSkillsMaxContextTokens(version: version)
                var fixes: [FixAction] = []
                if supportsKey, wanted > f.skillListingBudgetChars || f.skillListingUnit == "chars" {
                    fixes.append(FixAction(label: "Set skills.max_context_tokens = \(wanted)", kind: .codexSetKey(table: "skills", key: "max_context_tokens", literal: "\(wanted)")))
                }
                let over = f.skillListingUnit == "tokens" ? "\(Format.tokens(f.skillListingChars)) tokens" : "\(f.skillListingChars.formatted()) chars"
                let budget = f.skillListingUnit == "tokens" ? "\(Format.tokens(f.skillListingBudgetChars)) tokens" : "\(f.skillListingBudgetChars.formatted()) chars"
                add("context.codex.budget", omitted > 0 ? .high : .medium, .context, .codex, "Codex skills list exceeds its \(budget) budget: \(effect)",
                    "Codex renders one line per skill (name, description, file path) and budgets the list at \(f.skillBudgetSource). Your \(n) skills need \(over); \(effect). Codex shows a one-line warning but no names. Disable skills you do not use in Codex, or raise the budget" + (supportsKey ? "." : " (Codex reads skills.max_context_tokens from \(ContextForecaster.codexSkillsMaxContextTokensSince) on; this Mac's runs \(version ?? "an unknown version")).") + " First seen in \(FS.abbreviate(f.projectPath)).",
                    evidence: f.culledSkills.prefix(12).map { "Omitted: \($0)" } + (omitted == 0 ? f.truncatedSkillDescriptions.prefix(8).map { "Shortened: \($0)" } : []), paths: [codex.configPath], fixes: fixes,
                    metrics: [FixMetric(kind: .skillListing, label: "Codex skills list", forecastKey: f.key),
                              FixMetric(kind: .culledSkills, label: "Skills omitted", forecastKey: f.key)])
            }
        }
        // Heavy startup: absolute threshold, one finding per agent, the largest contributor named.
        for agent in AgentKind.allCases {
            // Ranked largest first, then by path, because `forecasts` is a dictionary and `sorted(by:)` is
            // not documented as stable: two projects whose measured median is equal swapped places between
            // launches, and the finding's title, its evidence list and its "Open …" buttons all name `worst`.
            // The same discipline as `representativeForecast`, `stableID` and the final sort below.
            let heavy = forecasts.values.filter { $0.agent == agent && ($0.measuredMedian ?? 0) >= Self.heavyStartupTokens }
                .sorted {
                    let l = $0.measuredMedian ?? 0, r = $1.measuredMedian ?? 0
                    return l != r ? l > r : $0.projectPath < $1.projectPath
                }
            guard let worst = heavy.first, let worstMedian = worst.measuredMedian else { continue }
            // The headline numbers describe `worst`, so the items named as its largest must come from `worst`.
            // Pooling them across every heavy project put another project's CLAUDE.md in the text — and in the
            // "Open …" buttons — for a file that contributes nothing to the number in the title.
            let top = worst.items
                .filter { $0.category != .systemPrompt && !$0.deferred && $0.tokens > 0 }
                .sorted { $0.tokens > $1.tokens }
                .prefix(3)
            let topText = top.map { "\(FS.abbreviate($0.path ?? $0.label)) ≈\(Format.tokens($0.tokens)) tok" }.joined(separator: ", ")
            // Severity follows what the user can actually act on, not the headline number. On this Mac the
            // agent's own system prompt is 74–88 % of what loads, and a high-severity finding about tokens
            // nobody can remove is a false alarm.
            let baseline = worst.vendorBaseline
            let yours = worst.namedControllable
            let editable = worst.editableControllable
            let calibrated = worst.items.first { $0.category == .systemPrompt }?.note?.lowercased().hasPrefix("calibrated") == true
            // Severity follows what Herdway can name as yours, not the headline total. The alternative — the
            // whole measured median minus the baseline — would also charge you for the residual Herdway cannot
            // attribute to anything, which is not something anyone can act on.
            let sev: FindingSeverity = yours >= 25_000 ? .high : yours >= 10_000 ? .medium : .info
            var detail = "Measured from the first API request of each session in \(FS.abbreviate(worst.projectPath)); every turn re-sends it, and cached reads still cost a tenth of the input price. "
                + "\(Format.tokens(baseline)) tokens of it are \(agent.shortName)'s own system prompt and built-in tools (\(calibrated ? "calibrated from your sessions" : "estimate"), vendor-side and not yours to trim). "
                + "Herdway can name \(Format.tokens(yours)) that is yours"
                + (editable < yours ? ", of which \(Format.tokens(editable)) sits in files you can edit — the rest are defaults \(agent.shortName) ships and you can switch off" : "")
                + ". Largest in this project: \(topText.isEmpty ? "none identified" : topText). Severity follows the \(Format.tokens(yours)) Herdway can name, not the \(Format.tokens(worstMedian)) total."
            if let gap = worst.unattributedStartup, abs(gap) >= 1_000 {
                // The baseline is itself a median residual across sessions, so this is a deviation from the
                // typical project rather than unexplained content. Saying otherwise over-claims.
                detail += gap > 0
                    ? " A further \(Format.tokens(gap)) is above the calibrated baseline plus everything Herdway named here — this project loads more unnamed content than the typical one, or Herdway is missing an item in it. It is left unattributed rather than blamed on anything."
                    : " Herdway's named items plus the baseline run \(Format.tokens(-gap)) above what was measured here, so they are an over-estimate for this project."
            }
            detail += " The Projects view has the per-project breakdown."
            add("context.heavy.\(agent.rawValue)", sev, .context, agent,
                "\(Format.tokens(yours)) of the \(Format.tokens(worstMedian)) tokens that load before your first prompt are yours to trim (worst of \(heavy.count) \(agent.shortName) project\(heavy.count == 1 ? "" : "s"))",
                detail,
                evidence: ["\(FS.abbreviate(worst.projectPath)): \(Format.tokens(baseline)) vendor · \(Format.tokens(yours)) yours" + (worst.unattributedStartup.map { " · \(Format.tokens($0)) unattributed" } ?? "")]
                    + heavy.prefix(7).map { "\(FS.abbreviate($0.projectPath)): median \(Format.tokens($0.measuredMedian ?? 0)) over \($0.measuredFirstTurn.count) session\($0.measuredFirstTurn.count == 1 ? "" : "s")" },
                paths: top.compactMap(\.path),
                // Two items can live in the same file — a project's `.mcp.json` lists several servers — and
                // two buttons with the same label do the same thing. Deduplicating by path is not enough:
                // `~/.codex/plugins/…/.mcp.json` and `<project>/.mcp.json` are different files with the same
                // name, and the card showed "Open .mcp.json" twice with no way to tell them apart.
                fixes: Self.openFileFixes(Array(NSOrderedSet(array: top.compactMap(\.path)).compactMap { $0 as? String }).prefix(2)),
                metrics: [FixMetric(kind: .startupContext,
                                    label: "Startup context (\(agent.shortName), \(Format.projectName(worst.projectPath, fallback: "no project recorded")))",
                                    forecastKey: worst.key)])
        }
        // The same large files, sent in full again and again.
        //
        // Counted from `SessionRecord.fileReads`, which the indexer fills with the path the model asked Read
        // for and the characters that came back. Top-level Claude sessions only: a spawned run reads what its
        // parent told it to read, and counting both would charge one decision twice. Codex records name no
        // path, so this is a Claude finding by the shape of the data, not by choice.
        let readingSessions = sessions.sessions.filter { $0.agent == .claude && !$0.isChild }
        var readTotals: [String: FileReadTally] = [:]
        var readSessionCount: [String: Int] = [:]
        for r in readingSessions {
            for (path, tally) in r.fileReads {
                readTotals[path, default: FileReadTally()] += tally
                readSessionCount[path, default: 0] += 1
            }
        }
        let repeated = readTotals
            .filter { $0.value.reads >= Self.rereadMinimumReads && $0.value.chars >= Self.rereadMinimumChars && (readSessionCount[$0.key] ?? 0) >= Self.rereadMinimumSessions }
            // Tie-broken by path, for the reason given at `heavy` above: `readTotals` is a dictionary, the
            // finding's title names the first row and `prefix(8)` decides which paths reach the evidence and
            // the Open buttons. Two files whose characters happen to be equal must not trade places between
            // one launch and the next.
            .sorted { $0.value.chars != $1.value.chars ? $0.value.chars > $1.value.chars : $0.key < $1.key }
        if !repeated.isEmpty {
            let cal = sessions.toolCalibration
            func tokensFor(_ t: FileReadTally) -> Int { cal.tokens(chars: t.chars, results: t.reads, tool: "Read") + t.imageTokens }
            let total = repeated.reduce(0) { $0 + tokensFor($1.value) }
            let reads = repeated.reduce(0) { $0 + $1.value.reads }
            // The denominator is what these sessions' own context grew by, first request to last, so the share
            // is measured on the machine it is printed on. A finding that names a million tokens without
            // saying what fraction of the total they are over-claims: here they are 0.96 % of 110M.
            let growth = readingSessions.reduce(0) { $0 + Swift.max(0, ($1.lastContextTokens ?? 0) - ($1.firstTurnContextTokens ?? 0)) }
            let share = growth > 0 ? Double(total) / Double(growth) : 0
            let top = repeated[0]
            let one = repeated.count == 1
            add("context.reread", .info, .context, .claude,
                "The same large file\(one ? " is" : "s are") read again and again: ≈\(Format.tokens(total)) tokens over \(reads) reads "
                + (one ? "of \(URL(fileURLWithPath: top.key).lastPathComponent)" : "in \(Format.count(repeated.count, "file"))"),
                "Counted from the paths your sessions asked Read for, across the \(Format.count(readingSessions.count, "Claude session")) in this index. "
                + "Each was sent in full more than once, and in more than one session: \(Format.count(repeated.count, "file")), "
                + "≈\(Format.tokens(total)) tokens at \(String(format: "%.2f", cal.charsPerToken(for: "Read"))) characters per token"
                + (cal.isMeasured ? ", measured for Read on your own transcripts" : " — the published default, because no request pairs in your transcripts could be measured")
                + (growth > 0 ? ", or \(Format.percent(share, digits: share < 0.05 ? 2 : 0)) of the \(Format.tokens(growth)) these sessions' context grew by" : "")
                + ". That is a fact about how the sessions ran, not a verdict: a file read \(top.value.reads) times may have needed reading \(top.value.reads) times. "
                + "Reading with `offset` and `limit`, and starting a fresh session rather than resuming one, are your decisions; Herdway names the files.",
                evidence: repeated.prefix(8).map { "\(FS.abbreviate($0.key)) — \(Format.count($0.value.reads, "read")) in \(Format.count(readSessionCount[$0.key] ?? 1, "session")), ≈\(Format.tokens(tokensFor($0.value))) tokens" },
                paths: repeated.prefix(8).map(\.key),
                // Opening a file is the only thing Herdway offers here. It cannot re-read a transcript
                // differently, and nothing about a re-read is safe to delete or rewrite.
                fixes: Self.openFileFixes(repeated.prefix(2).map(\.key)), limitation: .contextJudgment)
        }
        // Local vs API time per project (Claude Code records both — except when it does not).
        //
        // `localShare` is nil for a session whose `lastAPIDuration` Claude Code wrote as 0, and a finding is
        // not allowed to invent one: it names the local time it measured instead of a percentage of a total
        // that is missing the model's own time.
        //
        // Filtered before it is truncated, and ranked by the local time itself rather than by the share: a
        // share of nil sorted below every recorded one, so `prefix(20)` reached 20 projects with a share
        // before it reached any without, and on this Mac — 58 breakdowns, 12 of them with no API time — the
        // branch below could never fire. `localMs` exists for both kinds, so it ranks them together.
        for l in latency.values
            .filter({ $0.accountedMs > 60_000 && (($0.localShare ?? 0) >= 0.2 || $0.localMs > 30_000) })
            // And tie-broken by path before the `prefix`, which is what makes this one worse than a shuffled
            // list: with more than twenty projects qualifying, two equal `localMs` at the boundary decide
            // whether a project *has* a finding at all. `latency` is a dictionary, so which of them that was
            // could change between launches minutes apart, with nothing about the machine having changed.
            .sorted(by: { $0.localMs != $1.localMs ? $0.localMs > $1.localMs : $0.projectPath < $1.projectPath }).prefix(20) {
            add("latency.local.\(l.projectPath)", (l.localShare ?? 0) >= 0.4 ? .high : .medium, .performance, .claude, Self.latencyTitle(l),
                "\(l.verdict). API \(l.apiTimeRecorded ? Format.duration(l.apiMs / 1000) : "not recorded") · tool execution \(Format.duration(l.toolMs / 1000)) · hooks \(Format.duration(l.hookMs / 1000)) (\(l.hookCount) runs). A separate Herdway bench measured \(Format.duration(l.mcpColdStartMs / 1000)) of MCP initialization; it was not observed blocking this session.",
                paths: [l.projectPath])
        }
        // ---- Transcripts the agent is about to delete ----
        //
        // Claude Code deletes a transcript once it is `cleanupPeriodDays` old — 30 unless set — and that is the
        // one loss Herdway cannot make up for later: a deleted session cannot be resumed, searched or counted by
        // anyone. The finding used to describe the loss in terms of the Overview's window and say that Herdway
        // "reads it, never writes it"; it now offers Claude Code's own switch through the same previewed,
        // backed-up, undoable settings write as every other fix (EXPERIENCE_PLAN T74, a deliberate reversal
        // recorded in §13). It still fires only while the retention is shorter than the window Herdway asks for,
        // so a person who chose 90 days or more is not asked again.
        for agent in AgentKind.allCases {
            guard let cov = sessions.coverage[agent], let retention = cov.retentionDays,
                  retention < sessions.requestedHistoryDays, cov.filesIndexed + cov.childFilesIndexed > 0 else { continue }
            let requested = sessions.requestedHistoryDays
            let own = sessions.sessions.filter { $0.agent == agent }
            let expiring = Self.sessionsNearingDeletion(own, retentionDays: retention)
            var evidence: [String] = []
            if expiring > 0 {
                evidence.append("\(Format.count(expiring, "session")) \(expiring == 1 ? "reaches" : "reach") \(retention) days old within \(Self.retentionWarningDays) days")
            }
            if let oldest = cov.storeOldest ?? cov.oldest {
                evidence.append("Oldest record still on disk: \(Format.date(oldest)) (\(cov.storeDepthDays() ?? retention) days ago)")
            }
            evidence.append("\(cov.filesIndexed) session\(cov.filesIndexed == 1 ? "" : "s") indexed" + (cov.childFilesIndexed > 0 ? " and \(cov.childFilesIndexed) spawned run\(cov.childFilesIndexed == 1 ? "" : "s")" : ""))
            // Only Claude Code publishes a retention setting today; the loop stays general so a second agent
            // that deletes its history is described the same way, without a switch Herdway has not verified.
            var fixes: [FixAction] = []
            if agent == .claude {
                let file = cov.retentionSource ?? ClaudeConfig.defaultUserSettingsPath
                let rate = Self.transcriptBytesPerDay(own, retentionDays: retention, storeDepthDays: cov.storeDepthDays())
                fixes = Self.retentionOptions(current: retention).map { days in
                    FixAction(label: "Keep transcripts \(Self.retentionLabel(days))",
                              kind: .claudeSetting(file: file, key: "cleanupPeriodDays", jsonValue: String(days)),
                              effect: Self.retentionEffect(from: retention, to: days, bytesPerDay: rate))
                }
            }
            if let source = cov.retentionSource { fixes.append(open(source)) }
            add("history.retention.\(agent.rawValue)",
                // "When you have time" rather than "for awareness" only while the default is deleting sessions
                // this week: a retention someone chose is their decision, and a quiet one is not urgent.
                cov.retentionIsDefault && expiring > 0 ? .low : .info, .config, agent,
                "\(agent.displayName) deletes transcripts after \(retention) days",
                (expiring > 0 ? (expiring == 1 ? "One of your sessions reaches" : "\(expiring) of your sessions reach") + " that age within \(Self.retentionWarningDays) days. " : "")
                + "\(agent.displayName) removes a transcript once it is \(retention) days old"
                + (cov.retentionIsDefault ? " — its default, because `cleanupPeriodDays` is not set" : ", as `cleanupPeriodDays` asks")
                + (cov.retentionSource.map { " in \(FS.abbreviate($0))" } ?? "")
                + ". A deleted session cannot be resumed, searched or counted again, by \(agent.shortName) or by Herdway, and nothing brings it back. "
                + (fixes.count > 1 ? "Keeping transcripts longer is \(agent.shortName)'s own setting; the change is previewed first and can be undone. " : "")
                + "Until then the Overview compares agents over the \(retention) days every agent still has, not the \(requested) it asks for.",
                evidence: evidence,
                paths: cov.retentionSource.map { [$0] } ?? [],
                fixes: fixes, limitation: .deletedHistory)
        }

        out += Self.quotaFindings(quota, sessions: sessions)
        // Herdway's own leftovers. Before the test suite was sandboxed it backed its fixtures up into the real
        // folder; the app should offer to clear them rather than leave its own litter for the user to find.
        let strayBackups = Backups.testArtifacts()
        if !strayBackups.isEmpty {
            let bytes = strayBackups.reduce(Int64(0)) { $0 + $1.bytes }
            add("hygiene.testbackups", .info, .hygiene, nil, "\(strayBackups.count) backups in Herdway's own folder came from its test suite",
                "These are copies of temporary fixtures, not of any file of yours — each one records a source path under a `herdway-tests-…` temp directory. Herdway's tests now write into their own sandbox, so no new ones appear; these are what earlier runs left behind.",
                evidence: strayBackups.prefix(3).map { URL(fileURLWithPath: $0.path).lastPathComponent },
                paths: [Backups.root.path],
                fixes: [FixAction(label: "Move all to Trash", kind: .trashMany(paths: strayBackups.map(\.path)), destructive: true), reveal(Backups.root.path)],
                reclaim: bytes)
        }
        // Instruction-file drift (CLAUDE.md vs AGENTS.md).
        out += Self.driftFindings(files: inv.instructionFiles)
        // Transcripts too large to resume comfortably.
        // Not Antigravity's: a conversation file there is one part of its store — its index goes on listing the
        // conversation without it — and Antigravity deletes a conversation itself (the `/resume` picker's f4).
        for s in sessions.sessions where s.transcriptBytes > 200_000_000 && !s.transcriptPath.hasPrefix("db:") && s.agent != .antigravity {
            let why = switch s.agent {
            case .claude: "Claude Code re-reads the whole file on resume and has hung on multi-GB transcripts (anthropics/claude-code#22365)."
            case .codex: "Codex loads the rollout on resume; files this size make `codex resume` slow and the thread list sluggish."
            default: "\(s.agent.displayName) loads the whole file to resume this session; files this size make resuming slow."
            }
            // Codex's database keeps the thread after its rollout is removed, archived threads included.
            // A raw Trash move leaves a broken resume target and makes the next index fall back to the
            // database's unsplit token total. Let Codex manage its own history.
            let advice = s.agent == .codex
                ? " Start a fresh session for this work. Manage this thread's history in Codex; removing its rollout alone leaves its database entry behind."
                : " Start a fresh session for this work and archive or trash the file when you no longer need to resume it."
            let fixes = s.agent == .codex ? [reveal(s.transcriptPath)]
                : [reveal(s.transcriptPath), FixAction(label: "Move to Trash", kind: .trash(path: s.transcriptPath), destructive: true)]
            add("transcript.huge.\(s.id)", .medium, .disk, s.agent, "\(Format.bytes(s.transcriptBytes)) transcript: \(s.title.prefix(60))",
                why + advice, paths: [s.transcriptPath], fixes: fixes,
                reclaim: s.agent == .codex ? nil : s.transcriptBytes)
        }
        // Orphaned MCP server processes.
        if !runtime.orphans.isEmpty {
            let o = runtime.orphans
            add("runtime.orphans", o.count >= 5 || runtime.orphanRSS > 500_000_000 ? .high : .medium, .performance, nil, "\(o.count) orphaned MCP server process\(o.count == 1 ? "" : "es") using \(Format.bytes(runtime.orphanRSS))",
                "Their parent agent has exited (they now belong to launchd) but the servers keep running (anthropics/claude-code#1935, #40667). They hold memory and, for servers with side effects, connections. Quit sends SIGTERM after checking the PID still runs the same command.",
                evidence: o.prefix(8).map { p in "pid \(p.pid) · \(Format.bytes(p.rssBytes)) · up \(Format.duration(p.elapsedSeconds)) · \(p.matchedMCPServer.map { "\($0) (\(p.agent?.shortName ?? "configured server"))" } ?? String(p.command.prefix(80)))" },
                fixes: [FixAction(label: "Quit all \(o.count)", kind: .terminateProcesses(pids: o.map(\.pid), commands: o.map(\.command)), destructive: true)] + o.prefix(3).map { FixAction(label: "Quit pid \($0.pid)", kind: .terminateProcess(pid: $0.pid, command: $0.command), destructive: true) })
        }
        // Claude Code's own cut, as the listing models it (`ClaudeSkillListing.cut`): the description and `when_to_use`
        // joined by " - ", counted in UTF-16 units, and only on a line that shows it. Counted as the two side by side in
        // characters, a 2,000-character description no listing carries — `disable-model-invocation`, name-only — drew
        // this card, and one its join or its emoji put over the line did not.
        for s in inv.skills where s.visibleTo.contains(.claude) && s.configuration(for: .claude).isListed
            && ClaudeSkillListing.overrideMode(s) != "name-only" {
            let listed = ClaudeSkillListing.descriptionText(s.description, whenToUse: s.whenToUse).utf16.count
            guard listed > claude.skillListingMaxDescChars else { continue }
            add("context.desc.\(s.id)", .medium, .context, .claude, "Skill “\(s.name)” description is truncated",
                "\(listed) characters; Claude Code cuts descriptions at \(claude.skillListingMaxDescChars). The truncated tail is wasted and the trigger conditions may be lost.", paths: [s.skillFilePath], fixes: [open(s.skillFilePath)])
        }
        // A file that is on disk, that an agent will load, and that Herdway could not read is not an oversized
        // file — it is a hole in the inventory, and it is the failure mode that kept the app's own window off
        // the screen. It gets its own finding rather than being filed under "oversized".
        let unreadable = inv.instructionFiles.filter { $0.unreadable && !$0.loadedBy.isEmpty }
        if !unreadable.isEmpty {
            // "Within N seconds" is a claim about a timeout, and not every one of these is one. A read under a
            // folder whose consent dialog is still on screen, or one after the scan's timeout budget is spent,
            // is `.skipped` — never attempted, so it took no time at all — and a read that failed outright
            // (EACCES, EIO) returned immediately. The deadline is named only where every file actually missed
            // it; otherwise the title says what is true of all of them and the evidence carries each one's own
            // reason, which is what `GuardedIO.Outcome.explanation` is for.
            let timedOut = unreadable.count { if case .timedOut = inv.io.outcome(for: $0.path) { return true } else { return false } }
            let one = unreadable.count == 1
            add("io.unreadable.instructions", .high, .config, unreadable.first?.loadedBy.sorted { $0.rawValue < $1.rawValue }.first,
                "\(unreadable.count) instruction file\(one ? "" : "s") could not be read"
                    + (timedOut == unreadable.count ? " within \(Format.duration(inv.io.deadline))" : ""),
                "The file\(one ? " is" : "s are") on disk and the agent\(one ? " that loads it does" : "s that load them do") so on every session, but Herdway could not read \(one ? "it" : "them"), so nothing below \(one ? "it" : "them") is counted. A blocking open looks the same whatever causes it: a pipe, a stalled network volume, an evicted iCloud file, or macOS waiting for you to grant access to the folder — and a scan that has already waited out its timeout budget stops attempting the rest, which is why some of these may never have been opened at all. Settings ▸ Diagnostics lists the slowest reads of the last scan.",
                evidence: unreadable.prefix(8).map { "\(FS.abbreviate($0.path)): \($0.warnings.first ?? "not read")" },
                paths: unreadable.map(\.path), fixes: Self.openFileFixes(unreadable.prefix(2).map(\.path)))
        }
        // Only a file some agent loads: one that another file shadows — AGENTS.md beside an AGENTS.override.md —
        // costs no session anything, and this card's detail says it does, on every start.
        for r in inv.instructionFiles where !r.warnings.isEmpty && !r.unreadable && !r.loadedBy.isEmpty {
            let sev: FindingSeverity = r.kind == .memoryIndex ? .medium : (r.tokensEstimate > 8000 ? .high : .medium)
            // The title used to be "\(kind.displayName) is oversized: \(fileName)", and for every kind that can
            // reach this finding the display name *is* the file name — so it read "CLAUDE.md is oversized:
            // CLAUDE.md". `displayLabel` says the name once and keeps the kind only where the kind is a
            // directory and the file name is arbitrary. The path moved into the detail, because two projects
            // with an oversized CLAUDE.md now produce two identically-titled cards and the path is the only
            // thing that tells them apart before the card is expanded.
            add("context.instr.\(r.path)", sev, .context, r.loadedBy.sorted { $0.rawValue < $1.rawValue }.first, "\(r.displayLabel) is oversized",
                r.warnings.joined(separator: " ") + " (\(FS.abbreviate(r.path)) · ≈\(Format.tokens(r.tokensEstimate)) tokens on every session start, loaded by \(r.loadedBy.map(\.shortName).sorted().joined(separator: ", ")))", paths: [r.path], fixes: [open(r.path), reveal(r.path)])
        }
        for r in inv.instructionFiles where !r.missingImports.isEmpty && !r.loadedBy.isEmpty {
            let agent = r.loadedBy.contains(.claude) ? AgentKind.claude
                : (r.loadedBy.sorted { $0.rawValue < $1.rawValue }.first ?? .claude)
            let file = URL(fileURLWithPath: r.path).lastPathComponent
            let title = agent == .antigravity
                ? "Missing includes in \(file)"
                : "Missing @imports in \(file)"
            let detail: String
            if agent == .antigravity {
                detail = "Antigravity cannot resolve these includes: \(r.missingImports.joined(separator: ", "))"
            } else if r.loadedBy.contains(.antigravity) {
                detail = "Claude Code and Antigravity cannot resolve these imports: \(r.missingImports.joined(separator: ", "))"
            } else {
                detail = "Claude Code will report these imports as unresolved: \(r.missingImports.joined(separator: ", "))"
            }
            add("context.imports.\(r.path)", .low, .config, agent, title, detail, paths: [r.path], fixes: [open(r.path)])
        }

        // ---- MCP ----
        var resolvedContexts: [String: [ResolvedMCP]] = [:]
        var mcpDeclarations: [MCPServerRecord] = []
        let checkedContexts = CapabilityResolver.currentBenchEvidence(in: inv, bench: bench)
        for server in inv.mcpServers {
            let key = server.agent.rawValue + "|" + (server.projectPath ?? "")
            if resolvedContexts[key] == nil {
                resolvedContexts[key] = CapabilityResolver.mcp(in: inv, agent: server.agent, project: server.projectPath)
            }
            guard let item = resolvedContexts[key]?.first(where: { $0.id == server.id }) else { mcpDeclarations.append(server); continue }
            // A focused check made in a detected project stays attached to that resolved context, rather
            // than being discarded because this declaration's physical owner is user configuration.
            var record = checkedContexts[server.id]?.resolution.server ?? item.server
            record.enabled = (checkedContexts[server.id]?.resolution.state ?? item.state).isAvailable
            if item.state.availability == .unknown {
                add("mcp.unknown.\(server.id)", .info, .config, server.agent, "MCP configuration needs inspection: \(server.name)",
                    item.state.reason, paths: [server.sourceFile], fixes: [open(server.sourceFile)])
            }
            mcpDeclarations.append(record)
        }
        // How many enabled servers of each kind have no bench result. Counted before the loop so each member
        // of a group can print the same header; the count is a fact about this scan, not an inference.
        var unbenched: [String: Int] = [:]
        for s in mcpDeclarations where s.enabled && CapabilityResolver.benchResult(bench[s.id], for: s, requiresFingerprint: inv.capabilityPolicies != nil) == nil {
            let key = s.transport == .stdio
                ? (!s.commandFound ? "mcp.unmeasured.stdio.missing"
                   : s.requiresCheckApproval ? "mcp.unmeasured.stdio.approval" : "mcp.unmeasured.stdio")
                : "mcp.unmeasured.http"
            unbenched[key, default: 0] += 1
        }
        let claudeSessionCount = sessions.sessions.filter { $0.agent == .claude && !$0.isChild }.count
        for s in mcpDeclarations {
            let label = "\(s.name) (\(s.agent.shortName)\(s.projectPath.map { ", \(URL(fileURLWithPath: $0).lastPathComponent)" } ?? ""))"
            if s.enabled && !s.commandFound && s.transport == .stdio {
                add("mcp.notfound.\(s.id)", .high, .performance, s.agent, "MCP server command not found: \(label)",
                    "`\(s.command ?? "")` is not on the login PATH, so this configured server cannot be launched from that environment. Fix the command or disable the server.", paths: [s.sourceFile],
                    fixes: [open(s.sourceFile)] + disableFix(s, claude: claude))
            }
            if s.enabled && !s.unresolvedEnvVars.isEmpty {
                add("mcp.env.\(s.id)", .medium, .config, s.agent, "Unset environment variables for \(label)", "Referenced but not defined in your login shell: \(s.unresolvedEnvVars.joined(separator: ", ")). The server will start without them and probably fail its first call.", paths: [s.sourceFile], fixes: [open(s.sourceFile)])
            }
            if let b = CapabilityResolver.benchResult(bench[s.id], for: s, requiresFingerprint: inv.capabilityPolicies != nil) {
                // Not for a result that is the bench's own limit (`isBenchLimit`): that is not a server that failed.
                if !b.ok, s.enabled, !b.isBenchLimit {
                    add("mcp.bench.fail.\(s.id)", .high, .performance, s.agent, "Herdway's MCP check failed at \((b.failedStage ?? .initialize).label): \(label)", MCPDiagnosticRedactor.redact(b.error ?? "unknown error", server: s, environment: environment), evidence: b.stderrTail.isEmpty ? [] : [MCPDiagnosticRedactor.redactTail(b.stderrTail, maxLength: 400, server: s, environment: environment)], paths: [s.sourceFile], fixes: [open(s.sourceFile)] + disableFix(s, claude: claude))
                } else if b.ok, s.enabled {
                    // Only while it is enabled, as the failure above and every other MCP finding are: the bench result
                    // outlives the switch, so a server the person had just disabled on this finding's advice kept the
                    // same high finding, with the same "Disable" button, and the badge never cleared.
                    // The timeout this server is actually measured against, not a fixed 10 s. `config.toml`
                    // on this Mac sets `startup_timeout_sec = 120` for one server, and comparing its cold
                    // start with Codex's default said it "exceeds the timeout" when it does no such thing.
                    // Claude Code's own limit is `MCP_TIMEOUT` (30 s by default, set in ms); agents that
                    // publish no such switch get no timeout claim at all, only the cost.
                    let timeout = MCPStartupTimeout(server: s, environment: environment, version: inv.agentStatus(s.agent)?.version)
                    if let limit = timeout.seconds, b.initializeMs > limit * 1000 {
                        add("mcp.bench.slow.\(s.id)", .high, .performance, s.agent, "Herdway's MCP bench took \(Format.millis(b.initializeMs)) to initialize: \(label)",
                            "This separate bench exceeded \(timeout.description). It does not establish how long a past session waited, or whether the agent connected in the background. "
                            + (s.agent == .codex ? "Raise startup_timeout_sec or replace the launcher (npx-based servers resolve packages on every run)."
                                                 : "Raise \(timeout.key ?? "the timeout") or replace the launcher (npx-based servers resolve packages on every run), or disable the server where it is not needed."),
                            paths: [s.sourceFile],
                            // The editor only writes ~/.codex/config.toml, so the fix is offered only for a server
                            // defined there; for a project's own config.toml it would have created a second,
                            // command-less table in the user file.
                            fixes: (s.agent == .codex && s.scope == .user ? [FixAction(label: "Set startup_timeout_sec = \(Int((b.initializeMs / 1000 * 2 / 10).rounded(.up)) * 10)", kind: .codexSetKey(table: CodexConfigEditor.tableName(forServer: s.name), key: "startup_timeout_sec", literal: "\(Int((b.initializeMs / 1000 * 2 / 10).rounded(.up)) * 10)"))] : []) + disableFix(s, claude: claude),
                            metrics: [FixMetric(kind: .mcpColdStart, label: "\(s.name) cold start", serverID: s.id)])
                    } else if b.initializeMs > 3_000 {
                        // Slow, but inside the limit that is in force — a different finding, and a different
                        // severity, from one that says the agent will abandon the server.
                        let against = timeout.seconds.map { _ in " It is within \(timeout.description)." } ?? ""
                        add("mcp.bench.slowish.\(s.id)", .medium, .performance, s.agent, "Herdway's MCP bench took \(Format.millis(b.initializeMs)) to initialize: \(label)",
                            "This was a separate benchmark, not observed waiting in a past session.\(against) " + (s.command == "npx" ? "Review the launcher if startup matters to your workflow." : ""),
                            paths: [s.sourceFile])
                    }
                    // The tools the agent exposes, after its own allow and deny lists — the same count the forecast
                    // charges. This finding's advice is to set `enabled_tools`, and measured on every tool the
                    // server has it could never clear once someone did.
                    let exposed = ContextForecaster.exposedTools(b, server: s)
                    // Claude Code sends a server's schemas in full where tool search is off, `alwaysLoad` is set or `auto`
                    // keeps them — in any project whose stack charged it so (T94), the finding applies there too.
                    let eager = s.agent.loadsMCPSchemasEagerly
                        || (s.agent == .claude && ContextForecaster.claudeLoading(of: s.id, in: forecasts).contains { $0.mode == .sent })
                    if eager, exposed.tokens > 5_000 {
                        add("mcp.bench.tokens.\(s.id)", .medium, .context, s.agent, "\(label) adds ≈\(Format.tokens(exposed.tokens)) tokens of tool schemas to every request",
                            "\(s.agent.displayName) sends \(exposed.count == b.toolCount ? "all \(b.toolCount)" : "\(exposed.count) of its \(b.toolCount)") tool definitions with each model call. " + (s.agent == .codex ? "Use enabled_tools / disabled_tools to expose only what you need." : "Trim the tool set if the server supports it, or disable it in projects that do not use it."), paths: [s.sourceFile], fixes: [open(s.sourceFile)])
                    }
                }
            } else if s.enabled {
                if s.transport == .stdio {
                    let key = !s.commandFound ? "mcp.unmeasured.stdio.missing"
                        : s.requiresCheckApproval ? "mcp.unmeasured.stdio.approval" : "mcp.unmeasured.stdio"
                    let n = unbenched[key] ?? 1
                    let detail = !s.commandFound
                        ? "The command is not on the PATH, so the bench is skipped until it resolves."
                        : s.requiresCheckApproval
                        ? "Project and plugin servers are skipped by automatic and bulk benches. Open this server in MCP and use Review check… to approve a single check."
                        : autoBench
                        ? "Herdway benches user-scope stdio servers automatically after each scan (Settings ▸ Bench). If this finding persists, the last run was interrupted; use Check this server in the MCP inspector."
                        : "Herdway starts a server to time it only when you ask, because automatic timing is off (Settings ▸ Bench). Use Check this server in the MCP inspector to measure this one."
                    add("mcp.unmeasured.\(s.id)", .info, .performance, s.agent, "Not measured yet: \(label)", detail, paths: [s.sourceFile],
                        cause: n > 1 ? key : nil,
                        // No count in the headline: the card's own chip counts the rows it is showing, and
                        // the Doctor filters before it groups, so a baked scan-wide number would contradict
                        // the card it sits on.
                        causeTitle: n > 1 ? (!s.commandFound ? "stdio MCP servers have a command that is not on the PATH"
                                             : s.requiresCheckApproval ? "project or plugin stdio MCP servers await individual review"
                                             : "stdio MCP servers were not benched in the last scan") : nil)
                } else {
                    let n = unbenched["mcp.unmeasured.http"] ?? 1
                    add("mcp.unmeasured.\(s.id)", .info, .performance, s.agent, "Not measured: \(label) (HTTP)", "Remote servers are checked on demand only, because the request may need OAuth or count against a quota. Open this server in the MCP inspector and use \(s.requiresCheckApproval ? "Review check…" : "Check this server").", paths: [s.sourceFile],
                        cause: n > 1 ? "mcp.unmeasured.http" : nil,
                        causeTitle: n > 1 ? "HTTP MCP servers have not been benched" : nil)
                }
            }
            if s.enabled, s.usageCount >= 5, let rate = s.errorRate, rate >= 0.2 {
                add("mcp.errors.\(s.id)", rate >= 0.5 ? .high : .medium, .performance, s.agent, "\(Format.percent(rate)) of calls to \(label) failed (\(s.errorCount) of \(s.usageCount))",
                    "Counted from tool results the agent flagged as errors in the indexed sessions" + (s.timeoutCount > 0 ? "; \(s.timeoutCount) mention a timeout (Codex's tool_timeout_sec is 120 s by default; Claude Code takes a server's own `timeout`, in ms, or MCP_TOOL_TIMEOUT)" : "") + ". A server that fails this often costs the round trip and a retry turn each time. Check its logs, credentials and version; disable it if you do not need it.",
                    paths: [s.sourceFile], fixes: [open(s.sourceFile)] + disableFix(s, claude: claude))
            }
            // Only against Claude sessions to have called it in. The test was "any session of any agent", so an index
            // holding Codex threads alone — or one Claude's retention had emptied — reported every Claude server as
            // "not called … in 0 Claude sessions", with a fix that disables it.
            if s.enabled, s.usageCount == 0, s.agent == .claude, claudeSessionCount > 0 {
                add("mcp.unused.\(s.id)", .info, .hygiene, s.agent, "MCP server not called in the indexed sessions: \(label)", "No mcp__\(s.name)__* tool calls in \(Format.count(claudeSessionCount, "Claude session")). If this server is not needed, review its scope before disabling it; absence of recorded calls does not establish that it is unnecessary or blocking startup.", paths: [s.sourceFile], fixes: disableFix(s, claude: claude))
            }
            // One finding per secret, so one id per secret: two keys in one server's `env` produced two findings
            // sharing `mcp.secret.<server>`, and a card list keyed by id kept one of them.
            for issue in s.issues where issue.hasPrefix("Plaintext secret") {
                add("mcp.secret.\(s.id).\(issue)", .medium, .security, s.agent, "\(issue) for \(label)", "Secrets in config files end up in backups and shared dotfiles. Prefer ${VAR} references resolved from your shell or keychain.", paths: [s.sourceFile], fixes: [open(s.sourceFile)])
            }
        }

        // ---- Hooks ----
        for h in inv.hooks where h.enabled {
            // Keyed by what the hook runs, not by its place in the file (`HookRecord.id` carries the index), for
            // the reason the skill issues below are: deleting the hook above a reviewed one moved another hook's
            // problem onto the reviewed id, and the new problem stayed hidden under the old review.
            let hid = "\(h.agent.rawValue)|\(h.sourceFile)|" + Self.stableID("\(h.event)|\(h.matcher)|\(h.command)")
            if h.scriptExists == false {
                add("hook.missing.\(hid)", .high, .performance, h.agent, "Hook script missing: \(h.event) → \(URL(fileURLWithPath: h.scriptPath ?? h.command).lastPathComponent)", "The hook runs on \(h.firesOnEveryTool ? "every tool call" : h.event) and fails each time. Fix the path or remove the hook.", paths: [h.sourceFile], fixes: [open(h.sourceFile)])
            // Keyed on the scanner's own issue, which knows whether the script is the command itself. `interpreter
            // == nil` stood in for that and was wrong for every script with a shebang: `analyze` names the shebang's
            // interpreter for a script run by its path, so `#!/bin/bash` in a mode-644 hook — which fails with
            // "permission denied" on every run — drew no finding at all.
            } else if h.scriptExecutable == false, h.issues.contains(HookScanner.notExecutableIssue) {
                add("hook.exec.\(hid)", .high, .performance, h.agent, "Hook script is not executable: \(h.event)", "chmod +x \(Shell.quote(h.scriptPath ?? ""))", paths: [h.sourceFile],
                    // Quoted for a shell, not merely wrapped in double quotes: the path is a file name from the repository the hook
                    // lives in, and inside double quotes `$( )` and backticks in it still ran when the line was pasted.
                    fixes: [FixAction(label: "Copy chmod command", kind: .copyCommand(command: "chmod +x \(Shell.quote(h.scriptPath ?? ""))"))])
            }
            if h.firesOnEveryTool, h.estimatedStartupMs >= 40 {
                add("hook.slow.\(hid)", .low, .performance, h.agent, "\(h.interpreter ?? "hook") hook on every tool call (\(h.event))", "Interpreter start-up alone costs ≈\(Format.millis(h.estimatedStartupMs)) per tool call. Narrow the matcher (e.g. ^Bash$) or rewrite in shell.", paths: [h.sourceFile], fixes: [open(h.sourceFile)])
            }
            for issue in h.issues where issue.contains("regular expression") {
                add("hook.regex.\(hid)", .medium, .config, h.agent, "Invalid hook matcher: \(h.matcher)", issue, paths: [h.sourceFile], fixes: [open(h.sourceFile)])
            }
        }
        // Measured hook latency. Claude Code records two families and they are not nested: `pre_tool_hook_duration`
        // is charged per tool call (≈0.1 ms even when no hook matches), `hook_duration` times the hook runs
        // themselves, of every event type. The session is charged with the latter wherever it exists.
        for (path, e) in claude.projectEntries {
            let families = HookFamilies(metrics: e["lastSessionMetrics"] as? [String: Any])
            guard let h = families.charged, h.count > 20 else { continue }
            let name = URL(fileURLWithPath: path).lastPathComponent
            let scope = families.allHooks != nil ? "hook runs of every event type" : "pre-tool hook runs"
            let both = families.allHooks != nil && families.preTool != nil
                ? ["pre-tool family: \(families.preTool!.count) runs · \(Format.millis(families.preTool!.totalMs)) total (charged per tool call, not per hook)"] : []
            // A slow individual hook blocks the turn it runs in…
            if h.p95 > 100 || h.max > 2000 {
                add("hook.measured.\(path)", h.p95 > 500 ? .high : .medium, .performance, .claude, "Hooks are slow in \(name): p95 \(Format.millis(h.p95)), max \(Format.millis(h.max))",
                    "Claude Code measured \(h.count) \(scope) in the last session, costing \(Format.millis(h.totalMs)) in total. Whatever the hook waits on, the turn waits with it.",
                    evidence: ["p50 \(Format.millis(h.p50))", "p95 \(Format.millis(h.p95))", "max \(Format.millis(h.max))", "total \(Format.millis(h.totalMs))"] + both, paths: [path])
            }
            // …and a fast hook that runs on every event is just as expensive over a session.
            else if h.totalMs >= 5_000 {
                add("hook.total.\(path)", h.totalMs >= 30_000 ? .medium : .low, .performance, .claude, "Hooks cost \(Format.duration(h.totalMs / 1000)) in the last \(name) session",
                    "\(h.count) \(scope) at \(Format.millis(h.avg)) each. No single run is slow enough to notice, which is why this only shows up in the total. Narrow the matchers, or make the hook exit early on the events it does not care about.",
                    evidence: ["\(h.count) runs", "avg \(Format.millis(h.avg))", "p95 \(Format.millis(h.p95))", "max \(Format.millis(h.max))"] + both, paths: [path])
            }
        }

        // ---- Skills hygiene ----
        var byName: [String: [SkillRecord]] = [:]
        // Only copies whose SKILL.md was read: an unread one hashes to "", which compared as a diverged copy of every
        // real one — a folder moved and its old link left dangling read "has diverged copies". Its own finding says why.
        for s in inv.skills where s.scope != .plugin && !s.contentHash.isEmpty { byName[s.name, default: []].append(s) }
        for (name, all) in byName.sorted(by: { $0.key < $1.key }) where all.count > 1 {
            // Copies some agent can see side by side: the ones every project sees (user, shared and bundled
            // folders) together with one project's own. Every copy of a name used to be one group, so
            // `projE/.claude/skills/deploy` and `projF/.claude/skills/deploy` drew a medium "has diverged copies
            // … agents will behave differently depending on which folder they read" — about two folders no
            // session reads together.
            //
            // One folder reached by a symlink is one copy (`SkillGrouping.distinctFolders`). The finding's own
            // remedy is "keep one copy and symlink the other", and a skill already shared that way was reported
            // as installed in two places for as long as the link stood — a card nothing could clear.
            let everywhere = SkillGrouping.distinctFolders(all.filter { $0.projectPath == nil })
            var groups: [(key: String, members: [SkillRecord])] = [(name, everywhere)]
            for (project, own) in Dictionary(grouping: all.filter { $0.projectPath != nil }, by: { $0.projectPath ?? "" }).sorted(by: { $0.key < $1.key }) {
                groups.append(("\(name).\(project)", SkillGrouping.distinctFolders(everywhere + own)))
            }
            let candidates = groups.filter { $0.members.count > 1 }
            for group in candidates {
                let paths = group.members.map(\.path)
                // A group every member of which is in a larger group says nothing that one does not.
                if candidates.contains(where: { $0.members.count > paths.count && Set(paths).isSubset(of: Set($0.members.map(\.path))) }) { continue }
                if Set(group.members.map(\.contentHash)).count == 1 {
                    // The SKILL.md files match; nothing else in the folders was compared. "(identical)" and "Same content",
                    // over advice to keep one copy, could cost the scripts in which two copies of one SKILL.md differ.
                    let fixes = group.members.map { FixAction(label: "Reveal \(FS.abbreviate($0.path))", kind: .reveal(path: $0.path)) }
                    add("skill.dup.\(group.key)", .low, .hygiene, nil, "Skill “\(name)” is installed in \(paths.count) places (same SKILL.md)",
                        "The same SKILL.md in \(paths.map(FS.abbreviate).joined(separator: " and ")); Herdway compares that file, not the scripts or other files beside it. Agents that scan both folders list it twice; if the folders match, keep one copy and symlink the other (Codex, Cursor and OpenCode follow symlinked skill folders).",
                        paths: paths, fixes: fixes)
                } else {
                    let fixes = group.members.map { member -> FixAction in
                        let filePath = member.skillFilePath.isEmpty ? member.path : member.skillFilePath
                        return FixAction(label: "Open \(FS.abbreviate(filePath))", kind: .openInEditor(path: filePath))
                    }
                    add("skill.diverged.\(group.key)", .medium, .hygiene, nil, "Skill “\(name)” has diverged copies",
                        "The copies differ: \(paths.map(FS.abbreviate).joined(separator: " vs ")). Agents will behave differently depending on which folder they read.", paths: paths, fixes: fixes)
                }
            }
        }
        for s in inv.skills {
            if s.security.high > 0 {
                // The line itself, so the card can be judged where it is read. It used to list every kind of rule
                // there is — "instruction overrides, secret access, piped downloads, invisible characters…" — on all
                // eleven cards of this Mac's badge, and each needed a trip to the skill's Security tab to learn which.
                let title: String, detail: String
                if let lead = s.security.lead {
                    let place = FS.relativePath(of: URL(fileURLWithPath: lead.file), from: URL(fileURLWithPath: s.path))
                    title = "Skill “\(s.name)”: \(lead.title)"
                    let others = s.security.high - 1
                    // Redacted for the card: the Overview repeats it, and a line that sets a key quotes the key.
                    detail = "\(place), line \(lead.line): “\(SecurityScanner.cardExcerpt(lead.excerpt))”"
                        + (others > 0 ? " \(Format.count(others, "more high finding")) in the skill's Security tab." : "")
                } else {
                    title = "Skill “\(s.name)” contains patterns worth a review"
                    detail = "\(Format.count(s.security.high, "high finding")). Open the skill's Security tab for the lines."
                }
                // With the files that hold its high findings, so a review covers those files and no other (FindingReview).
                add(DoctorFinding.skillSecurityPrefix + s.id, .high, .security, s.agent, title, detail,
                    paths: [s.path] + (s.security.highFiles ?? []).filter { $0 != s.path }, fixes: [reveal(s.path)])
            }
            // Keyed by the kind of problem, not by its place in the list. The index was the id, so a skill whose
            // folder was renamed moved "No description" from 0 to 1 and gave "Front matter name differs" the id a
            // person had marked reviewed — hiding a new problem under an old review (FindingReviews). The kinds
            // are distinct where the texts are not: "Front matter name …" and "… did not parse" share 12 characters.
            // Not for a plugin's skills: that copy is the vendor's, installed into a cache the next update replaces,
            // so "Open in editor" offered an edit that could not last — eight such cards on this Mac, all in
            // OpenAI's and Google's own plugins.
            for issue in s.issues where s.pluginId == nil {
                let kind = issue.hasPrefix("Front matter did not parse") ? "parse"
                    : issue.hasPrefix("Front matter name") ? "name"
                    : issue.hasPrefix("No description") ? "description" : nil
                guard let kind else { continue }
                add("skill.issue.\(s.id).\(kind)", .low, .config, s.agent, "Skill “\(s.name)”: \(issue)", "Location: \(FS.abbreviate(s.path))", paths: [s.skillFilePath], fixes: [open(s.skillFilePath)])
            }
        }
        let unused = inv.skills.filter { $0.scope == .user && $0.configuration(for: .claude).isListed && $0.recordedUsage(for: .claude).count == 0 && !$0.recordedUsage(for: .claude).coverage.values.contains(where: \.incomplete) && ($0.modified ?? Date()) < Date().addingTimeInterval(-60 * 86400) && $0.visibleTo.contains(.claude) }
        if unused.count >= 3 {
            add("skill.unused", .info, .hygiene, .claude, "\(unused.count) user skills have no recorded use", "The available Claude Code history and counters contain no use of these names. Deleted history and earlier copies are not observed; this is not a recommendation to remove them. Skills: \(unused.prefix(8).map(\.name).joined(separator: ", "))\(unused.count > 8 ? "…" : "")", paths: unused.map(\.path))
        }
        for st in inv.strays {
            // A dangling link is never a `SkillRecord` — no SKILL.md is reachable through it — so this used to be
            // asked of the skills and could not fire; the scanner now files it as a stray under its own reason.
            if st.reason == SkillScanner.brokenSymlinkReason {
                let name = URL(fileURLWithPath: st.path).lastPathComponent
                let target = FS.symlinkTarget(URL(fileURLWithPath: st.path)).map { "Points to \($0), which does not exist." } ?? "Its target does not exist."
                add("skill.brokenlink.\(st.path)", .medium, .hygiene, st.agent, "Broken symlink: \(name)", target + " No agent loads a skill from it.",
                    paths: [st.path], fixes: [FixAction(label: "Move link to Trash", kind: .trash(path: st.path), destructive: true, cleanupLocation: st.cleanupLocation)])
                continue
            }
            let sev: FindingSeverity = st.reason.hasPrefix("Abandoned") ? .low : .info
            add("stray.\(st.path)", sev, .hygiene, st.agent, st.reason + ": " + URL(fileURLWithPath: st.path).lastPathComponent, FS.abbreviate(st.path) + " · " + Format.bytes(st.bytes), paths: [st.path],
                fixes: [FixAction(label: "Move to Trash", kind: .trash(path: st.path), destructive: true, cleanupLocation: st.cleanupLocation), reveal(st.path)], reclaim: st.bytes)
        }
        let strayTemp = inv.strays.filter { $0.reason.hasPrefix("Abandoned") || $0.reason.hasPrefix("Backup") }
        if strayTemp.count >= 3 {
            add("stray.batch", .low, .hygiene, nil, "\(strayTemp.count) leftover temp and backup files in agent folders", "Total \(Format.bytes(strayTemp.reduce(0) { $0 + $1.bytes })). These are never read by the agents.", paths: strayTemp.map(\.path),
                fixes: [FixAction(label: "Move all to Trash", kind: .trashMany(paths: strayTemp.map(\.path)), destructive: true)], reclaim: strayTemp.reduce(0) { $0 + $1.bytes })
        }
        // ---- Skills Claude Code cannot see ----
        // A project's `.agents/skills` is read by Codex and Antigravity and never by Claude Code (`SkillLinks`). Offered only
        // where Claude Code was used in the last 30 days: anywhere else the links would be clutter nobody reads.
        func joined(_ names: [String]) -> String {
            names.count <= 2 ? names.joined(separator: " and ") : names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
        }
        for gap in SkillLinks.gaps(inventory: inv, sessions: sessions.sessions) {
            let project = URL(fileURLWithPath: gap.project).lastPathComponent
            let names = gap.skills.map(\.directoryName)
            let one = names.count == 1
            let count = Format.count(names.count, "skill")
            let readers = Set(gap.skills.flatMap(\.visibleTo)).subtracting([.claude]).sorted { $0.rawValue < $1.rawValue }.map(\.displayName)
            let ran = Format.count(gap.sessions, "Claude Code session")
            var detail = (readers.isEmpty ? "Other agents read" : "\(joined(readers)) read\(readers.count == 1 ? "s" : "")")
                + " \(one ? "this skill" : "these skills") from \(project)'s .agents/skills. Claude Code reads a project's skills only from .claude/skills, so the \(ran) here in the last \(SkillLinks.recentDays) days ran without \(one ? "it" : "them"). Linking adds one relative link per skill in .claude/skills, pointing at the same folder, so every agent reads one copy and an edit reaches all of them; nothing is copied or moved."
            if SkillLinks.gitExclude(for: gap.project) != nil {
                detail += " Each link is listed in this repository's .git/info/exclude, which stays on this Mac, so Git shows none of them and they cannot be committed by accident."
            }
            // What Claude Code's skill list gains, by its own rendering (`ClaudeSkillListing`), against the budget the
            // forecast for this project measured: past it, Claude Code lists the least-used skills by name alone.
            let added = gap.skills.filter { !$0.disableModelInvocation }.reduce(0) { sum, s in
                let entry = ClaudeSkillListing.Entry(name: s.directoryName, description: ClaudeSkillListing.descriptionText(s.description, whenToUse: s.whenToUse))
                return sum + ClaudeSkillListing.width(ClaudeSkillListing.line(entry, maxDesc: claude.skillListingMaxDescChars)) + 1
            }
            let forecast = forecasts[ContextForecast.key(agent: .claude, projectPath: gap.project)]
                ?? forecasts[ContextForecast.key(agent: .claude, projectPath: ProjectAssembler.normalize(gap.project))]
            if added > 0 {
                if let f = forecast, f.skillListingBudgetChars > 0, f.skillListingUnit == "chars" {
                    let need = f.skillListingChars + added
                    detail += need > f.skillListingBudgetChars
                        ? " Claude Code's skill list here would then need \(need.formatted()) of its \(f.skillListingBudgetChars.formatted()) characters, so it would show its least-used skills by name only."
                        : " Claude Code's skill list here grows by \(added.formatted()) characters and stays within its \(f.skillListingBudgetChars.formatted())-character budget."
                } else {
                    detail += " Claude Code's skill list grows by about \(added.formatted()) characters."
                }
            }
            let both = Set(inv.installedAgents).intersection([.cursor, .opencode, .copilot]).sorted { $0.rawValue < $1.rawValue }.map(\.displayName)
            if !both.isEmpty { detail += " \(joined(both)) read\(both.count == 1 ? "s" : "") both folders and may list \(one ? "it" : "them") twice." }
            let evidence = ["Skills: " + names.prefix(12).joined(separator: ", ") + (names.count > 12 ? " and \(names.count - 12) more" : ""),
                            "\(ran) here in the last \(SkillLinks.recentDays) days" + (gap.lastSession.map { ", the latest \(Format.date($0))" } ?? "")]
            // A project Claude Code was opened in once or twice does not take one of the three places in "Next up".
            add("skill.reach.claude.\(Self.stableID(gap.project))", gap.sessions >= 3 ? .medium : .low, .config, .claude, "Claude Code can't see \(count) in \(project)",
                detail, evidence: evidence, paths: gap.skills.map(\.path),
                fixes: [FixAction(label: "Link \(count) for Claude Code", kind: .linkSkills(project: gap.project, names: names)),
                        reveal(URL(fileURLWithPath: gap.project).appending(path: SkillLinks.sharedFolder).path)])
        }

        // ---- Sub-agents ----
        for a in inv.subagents where !a.isValid {
            add("agent.invalid.\(a.id)", .medium, .config, a.agent, "Sub-agent file skipped: \(URL(fileURLWithPath: a.path).lastPathComponent)", a.skipReason ?? "invalid", paths: [a.path], fixes: [open(a.path)])
        }
        for a in inv.subagents where a.security.high > 0 {
            add("agent.sec.\(a.id)", .high, .security, a.agent, "Sub-agent “\(a.name)” contains patterns worth a review", "\(a.security.high) high-severity matches in its prompt.", paths: [a.path], fixes: [open(a.path)])
        }

        // ---- Plugins ----
        for p in inv.plugins where !p.issues.isEmpty {
            add("plugin.issue.\(p.id)", .low, .config, p.agent, "Plugin \(p.identifier): \(p.issues.first ?? "")", p.issues.joined(separator: " "), paths: p.path.map { [$0] } ?? [])
        }
        let disabledCached = inv.plugins.filter { $0.isCached && $0.sizeBytes > 20_000_000 && inv.pluginState($0, context: .all).availability == .disabled }
        if !disabledCached.isEmpty {
            add("plugin.disabled.cache", .info, .disk, nil, "\(disabledCached.count) disabled plugins keep \(Format.bytes(disabledCached.reduce(0) { $0 + $1.sizeBytes })) in cache", disabledCached.map { "\($0.identifier) \(Format.bytes($0.sizeBytes))" }.joined(separator: ", "), paths: disabledCached.compactMap(\.path))
        }

        // ---- Disk ----
        for e in disk.entries {
            let name = URL(fileURLWithPath: e.path).lastPathComponent
            // A folder walk that stopped at its entry limit measured a lower bound, which the Agents table marks with a
            // "+"; printed as the size, the card called a folder of 150,000 files the 80,000 it had counted.
            let size = (e.truncated ? "At least " : "") + Format.bytes(e.bytes)
            if e.agent == .codex, name.hasPrefix("logs_2.sqlite"), e.bytes > 200_000_000 {
                let free = disk.freeBytes.map { " The volume has \(Format.bytes($0)) free." } ?? ""
                add("disk.codex.logs.\(name)", DiskAudit.severity(reclaimable: e.bytes, free: disk.freeBytes), .disk, .codex, "Codex debug log \(name) is \(Format.bytes(e.bytes))", "This database only holds debug logs and keeps growing (openai/codex#22444). Quit every Codex process (CLI, desktop app, IDE extension), then move it to the Trash; Codex recreates it. Space is not released while a process still holds the file." + free, paths: [e.path],
                    fixes: [FixAction(label: "Move to Trash", kind: .trash(path: e.path), destructive: true), reveal(e.path)], reclaim: e.bytes)
            } else if e.reclaimable, e.bytes > 100_000_000 {
                add("disk.reclaim.\(e.path)", .low, .disk, e.agent, "\(size) of reclaimable data: \(FS.abbreviate(e.path))", (e.note ?? "Cache or log data.") + " Safe to trash when \(e.agent.displayName) is not running.", paths: [e.path],
                    fixes: [FixAction(label: "Move to Trash", kind: .trash(path: e.path), destructive: true), reveal(e.path)], reclaim: e.bytes)
            } else if e.category == "Transcripts", e.bytes > 2_000_000_000 {
                let guidance: String
                switch e.agent {
                case .claude: guidance = " Claude Code deletes transcripts after cleanupPeriodDays (currently \(claude.cleanupPeriodDays))."
                case .codex: guidance = " Manage conversation history in Codex; moving its files alone leaves the thread index pointing to missing history."
                default: guidance = " Archive or trash old threads you no longer need to resume."
                }
                add("disk.transcripts.\(e.path)", .medium, .disk, e.agent, "\(size) of session history: \(FS.abbreviate(e.path))", (e.note ?? "") + guidance, paths: [e.path], fixes: [reveal(e.path)])
            }
        }

        // ---- Trust hygiene ----
        // Sorted before `prefix`: both lists come out of dictionaries, whose order Swift seeds per process, so the
        // six paths the card showed were a different six on every launch. And `allProjects` is every
        // `[projects."…"]` table, trusted or not, which the title used to call trusted.
        let deadCodex = codex.allProjects.filter { !FS.isDirectory(URL(fileURLWithPath: $0)) }.sorted()
        if deadCodex.count >= 3 {
            let tempCount = deadCodex.filter { ProjectRecord.isTemporary(path: $0) }.count
            add("trust.codex.dead", .info, .hygiene, .codex, "\(deadCodex.count) Codex project entries point to missing folders", "config.toml keeps a [projects.\"…\"] table for each; \(tempCount) of them are temporary folders.", evidence: deadCodex.prefix(6).map { FS.abbreviate($0) }, paths: [codex.configPath], fixes: [open(codex.configPath)])
        }
        let deadClaude = claude.projectEntries.keys.filter { !FS.isDirectory(URL(fileURLWithPath: $0)) }.sorted()
        if deadClaude.count >= 3 {
            add("trust.claude.dead", .info, .hygiene, .claude, "\(deadClaude.count) Claude Code project entries point to missing folders", "They live in ~/.claude.json and are harmless, but they keep per-project settings and MCP approvals alive.", evidence: deadClaude.prefix(6).map { FS.abbreviate($0) })
        }
        // ---- Safety posture (informational) ----
        if let posture = Self.claudePermissionPosture(claude, bypassed: BypassedSessions.build(sessions.sessions)) { out.append(posture) }

        // ---- A session that stopped with changed files uncommitted (HANDOFF_PLAN T99) ----
        for stopped in stoppedWithEdits { out.append(Self.uncommittedEdits(stopped)) }
        if codex.doc["approval_policy"]?.string == "never" || codex.doc["sandbox_mode"]?.string == "danger-full-access" {
            add("safety.codex.full", .info, .security, .codex, "Codex runs with approvals off / full access", "approval_policy = never and/or sandbox_mode = danger-full-access in config.toml.", paths: [codex.configPath])
        }

        // ---- Builds newer than the ones the readers were verified on (awareness only) ----
        out.append(contentsOf: VerifiedVersions.findings(agents: inv.agents, sessions: sessions.sessions))

        // ---- A prompt you keep answering (RECORD_PLAN T93) ----
        // The rule Claude Code's own "don't ask again" writes, offered where a person kept approving one command. Held
        // behind `herdway.offerPromptRules` until a tester in Claude Code's default mode has tried it (the plan's stop rule).
        out += PromptRule.findings(sessions: sessions.sessions,
                                   userSettings: [(claude.userSettingsPath, claude.userSettings), (claude.localSettingsPath, claude.localSettings)],
                                   offer: offerPromptRules ?? PromptRule.offeredByDefaults)

        // The id is the last key, and it is what makes the order total. Without it two findings can tie on all
        // three — "CLAUDE.md is oversized" is the *file's* name, so two projects with an oversized one produce
        // the same severity, category and title — and `sorted(by:)` is not documented as stable, so which card
        // came first was decided by the order the findings happened to be appended in. Several families are
        // appended from a dictionary walk (`claude.projectEntries`, the drift pairs, the duplicate-skill
        // groups), which is the same defect `stableID` and `representativeForecast` were fixed for.
        // A setting fix whose file already holds the value it would write is not offered: its preview says
        // "Nothing would change", and a button that changes nothing undermines every button beside it.
        for i in out.indices { out[i].fixes.removeAll { Self.settingAlreadyInForce($0.kind, codex: codex) } }
        return out.sorted { ($0.severity, $0.category.rawValue, $0.title, $0.id) > ($1.severity, $1.category.rawValue, $1.title, $1.id) }
    }

    /// Findings whose evidence changes between scans. Rebuilding these is entirely in memory.
    static func quotaFindings(_ quota: QuotaSnapshot, sessions: SessionIndex) -> [DoctorFinding] {
        var out: [DoctorFinding] = []
        func add(_ id: String, _ severity: FindingSeverity, _ category: FindingCategory, _ agent: AgentKind,
                 _ title: String, _ detail: String, evidence: [String], limitation: FindingLimitation) {
            out.append(DoctorFinding(id: id, severity: severity, category: category, agent: agent,
                                     title: title, detail: detail, evidence: evidence, paths: [], fixes: [], limitation: limitation))
        }
        // Quota windows the agents cached.
        // Every cached window is tested, including the model-scoped one Claude Code marks active — which
        // tonight sits ten points above the all-models weekly the card used to show on its own.
        // A window whose own reset time has passed carries no current percentage — the same rule the menu-bar
        // title, the Overview grid and the verdict sentence now follow. The Overview lists such windows
        // explicitly as awaiting a newer reading; a finding stating "is 96 % used" would contradict all four.
        let now = Date()
        for w in quota.windows {
            let reading = QuotaReading(window: w, now: now)
            // Spend control can stop a window even below the percentage thresholds.
            guard let level = QuotaNotifier.level(reading) else { continue }
            let sev = max(w.severity, level == .exhausted ? .high : .medium)
            // Every record inside the window, sessions and the runs they spawned. Children are separate requests
            // against the same account, so leaving them out understated Codex by 57 % and Claude by a third.
            //
            // `QuotaBurn.build` and not a second grouping-and-sort of its own: this finding used to rank the
            // same groups by a raw token sum while the Overview card ranked them by what they cost at public
            // rates, so for one window the card's first row and the finding's first evidence line named
            // different sessions. The ranking, the counts and the sentence that says which unit was used all
            // come from the one value now.
            let burn = QuotaBurn.build(sessions: sessions.sessions, in: w)
            let status = w.spendControlReached == true
                ? "spend control reached (\(w.usedPercentWhole)% used)"
                : "quota is \(w.usedPercentWhole)% used"
            add("quota.\(w.id)", sev, .performance, w.agent,
                "\(w.agent.shortName) \(RoomElsewhere.windowName(reading)) \(status)" + (w.isActive ? " (the active window)" : "") + (w.resetsAt.map { " · resets \(Format.relative($0))" } ?? ""),
                "As cached by \(w.agent.displayName) at \(Format.date(w.fetchedAt)) in \(w.source). "
                + (w.isActive ? "\(w.agent.displayName) marks this the window currently in force. " : "")
                + (w.scopeLabel.map { "It is scoped to \($0), so it counts only part of what runs against the account and the sessions below are every session in the period, not the scoped subset. " } ?? "")
                + (w.spendControlReached == true ? "Spend control has been reached. " : "")
                // A window with no published start has no sessions Herdway can place inside it, which is not the
                // same fact as no session having fallen inside it — and the Overview's own card has always said
                // so. `~/.claude.json` publishes a `session` limit with `resets_at: null`, from which no start
                // can be derived, and the finding claimed a measured emptiness about it.
                + "Herdway cannot change the limit; it can show which sessions spent the window. " + (!burn.windowStartKnown ? "\(w.agent.displayName) published no start for this window — only how much of it is spent — so no session can be placed inside it." : burn.isEmpty ? "No indexed sessions fall inside this window." : burn.sessionsClause + ", largest first" + burn.spawnedClause + burn.carriedOverClause + ". " + burn.rankingSentence + " Either way it is a proxy: neither vendor publishes how each token is weighted against the limit."),
                // The share first, then the tokens — the pair the Overview's card already prints on each row,
                // and for the same reason. These rows are ranked by `burn.basis`, which is what each cost at
                // public rates wherever every record inside the window carries a published price; a list of
                // raw token totals under a sentence that says "largest first" is then not in the order it
                // claims, and the number that decided the order is nowhere on the line. `rankingSentence`
                // above says what the share is of.
                evidence: burn.rows.prefix(6).map { "\(burn.shareText($0)) · \($0.tokenText)" + ($0.childCount > 0 ? " (\(Format.tokens($0.childTokens)) from \($0.childCount) spawned runs)" : "") + " · \($0.session.projectLabel) · \($0.session.title.prefix(50))" }, limitation: .vendorQuota)
        }
        return out
    }

    static func updatingLiveFindings(_ findings: [DoctorFinding], quota: QuotaSnapshot, sessions: SessionIndex,
                                     stoppedWithEdits: [StoppedWithEdits]) -> [DoctorFinding] {
        let retained = findings.filter { !$0.id.hasPrefix("quota.") && !$0.id.hasPrefix(DoctorFinding.uncommittedEditsPrefix) }
        return (retained + quotaFindings(quota, sessions: sessions) + stoppedWithEdits.map { uncommittedEdits($0) })
            .sorted { ($0.severity, $0.category.rawValue, $0.title, $0.id) > ($1.severity, $1.category.rawValue, $1.title, $1.id) }
    }

    /// The headline of the local-overhead finding.
    ///
    /// With the model's own time recorded, the share is the headline: "of the accounted time", not "of the
    /// session's time" — the denominator is API + tool + hooks + MCP start-up, which on this Mac runs from
    /// 0.02× to 2.6× the length Claude Code recorded for the same session.
    ///
    /// Without it there is no share to take, and the headline has to name the component that actually admitted
    /// the finding. That is not always the hooks: the filter lets a project in on `localMs`, which is hook time
    /// **plus** Herdway's own bench of the servers the project loads, and either half alone can clear the 30 s it
    /// asks for. A project whose session recorded no hooks was headed "Hooks took 0 ms in the last session in
    /// X" over a detail naming 31 s of MCP cold start. The cold start is Herdway's number and the title says so,
    /// rather than borrowing the session's noun for it.
    static func latencyTitle(_ l: LatencyBreakdown) -> String {
        let project = Format.projectName(l.projectPath, fallback: "no project recorded")
        if let share = l.localShare {
            return "Recorded hooks were \(LatencyBreakdown.shareText(share)) of API + tool + hook time in \(project)'s last session"
        }
        if l.hookMs > 0 { return "Hooks took \(Format.duration(l.hookMs / 1000)) in the last session in \(project)" }
        return "No hook timing recorded for \(project)'s last session"
    }

    /// "Open <file>" buttons for a set of paths, with the parent folder added to any name that would otherwise
    /// appear twice, so each button says which file it opens.
    static func openFileFixes<S: Sequence<String>>(_ paths: S) -> [FixAction] {
        let list = Array(paths)
        var counts: [String: Int] = [:]
        for p in list { counts[URL(fileURLWithPath: p).lastPathComponent, default: 0] += 1 }
        return list.map { p in
            let url = URL(fileURLWithPath: p)
            let name = url.lastPathComponent
            let parent = url.deletingLastPathComponent().lastPathComponent
            let label = (counts[name] ?? 0) > 1 && !parent.isEmpty ? "\(parent)/\(name)" : name
            return FixAction(label: "Open \(label)", kind: .openInEditor(path: p))
        }
    }

    /// A short identifier for a finding whose natural key is a long list.
    ///
    /// `hashValue` was used here, and Swift seeds it per process: the same finding got a different id on every
    /// launch, so the Doctor list re-identified its rows on each scan and any row the user had expanded
    /// collapsed under them. A digest is stable.
    static func stableID(_ key: String) -> String { String(FS.sha256(Data(key.utf8)).prefix(12)) }

    // MARK: Fixes that change something

    /// The listing-budget fractions worth offering: at most two of 2 %, 4 % and 8 % that are above the one in
    /// force. Past 8 % nothing is offered — a larger listing is a reason to disable skills, not to keep raising.
    static func listingBudgetSteps(above current: Double) -> [Double] {
        Array([0.02, 0.04, 0.08].filter { $0 > current + 1e-9 }.prefix(2))
    }

    /// A fraction as the JSON literal a settings file would hold: `0.02`, not `0.020000000000000000416`.
    static func jsonNumber(_ value: Double) -> String {
        var s = String(format: "%.4f", value)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    /// Whether a settings fix would write the value its file already holds. Only the two kinds that set one
    /// key to one literal can be asked this without planning the whole write; every other kind is chosen from
    /// the current state where it is built.
    static func settingAlreadyInForce(_ kind: FixKind, codex: CodexConfig) -> Bool {
        switch kind {
        case .claudeSetting(let file, let key, let json):
            guard let current = JSONC.strictObject(at: URL(fileURLWithPath: file))?[key],
                  let wanted = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]) else { return false }
            return NSDictionary(dictionary: ["v": current]).isEqual(to: ["v": wanted])
        case .codexSetKey(let table, let key, let literal):
            let tablePath = TOMLParser.parse("[\(table)]").headers.first?.path ?? table.split(separator: ".").map(String.init)
            guard let current = codex.doc.value(at: tablePath + [key]) else { return false }
            if let n = Int(literal) { return current.int == n }
            if let b = Bool(literal) { return current.bool == b }
            return false
        default:
            return false
        }
    }

    // MARK: Transcript retention

    /// How far ahead the retention finding looks for sessions about to be deleted.
    static let retentionWarningDays = 7

    /// The retentions the finding offers, each longer than the one in force. Claude Code rejects 0 and has no
    /// "never" (2.1.280: "cleanupPeriodDays must be at least 1 … set a large number"), so neither is offered.
    static func retentionOptions(current: Int) -> [Int] { [90, 365].filter { $0 > current } }

    static func retentionLabel(_ days: Int) -> String { days == 365 ? "1 year" : "\(days) days" }

    /// Top-level sessions within `retentionWarningDays` of the age at which the agent deletes them, or past
    /// it and still on disk because the agent has not started since. Aged by their last record, which is what
    /// the file's modification time — the agent's own measure — follows.
    static func sessionsNearingDeletion(_ records: [SessionRecord], retentionDays: Int, now: Date = Date()) -> Int {
        let threshold = now.addingTimeInterval(-Double(max(0, retentionDays - retentionWarningDays)) * 86_400)
        return records.filter { r in
            guard !r.isChild, let last = r.endedAt ?? r.startedAt else { return false }
            return last <= threshold
        }.count
    }

    /// Bytes of transcript this agent writes per day here, from the records still on disk; nil when none carry
    /// a size. Spawned runs are included: they are files the same sweep deletes and a longer retention keeps.
    static func transcriptBytesPerDay(_ records: [SessionRecord], retentionDays: Int, storeDepthDays: Int?, now: Date = Date()) -> Int64? {
        let days = max(1, min(retentionDays, storeDepthDays ?? retentionDays))
        let since = now.addingTimeInterval(-Double(days) * 86_400)
        let bytes = records.reduce(Int64(0)) { sum, r in
            guard let last = r.endedAt ?? r.startedAt, last >= since else { return sum }
            return sum + max(0, r.transcriptBytes)
        }
        return bytes > 0 ? bytes / Int64(days) : nil
    }

    /// What a longer retention changes, in the preview's own words: what is kept, what it costs on disk at this
    /// Mac's rate, that the conversations stay here longer, and that nothing deleted comes back.
    static func retentionEffect(from current: Int, to days: Int, bytesPerDay: Int64?) -> String {
        let disk = bytesPerDay.map {
            "At this Mac's recent rate, about \(Format.bytes($0)) of transcripts a day, that holds about \(Format.bytes($0 * Int64(days - current))) more on disk once the longer window has filled. "
        } ?? "Herdway could not measure how quickly transcripts grow on this Mac, so it cannot say how much more disk that holds. "
        return "Claude Code keeps each transcript until it is \(retentionLabel(days)) old instead of \(current) days, from its next start. "
            + "Transcripts it has already deleted do not come back. " + disk
            + "Your conversations — and any code, paths or keys they quote — stay on this Mac for that long."
    }

    /// The Claude Code safety-posture card, or nil.
    ///
    /// Prompts are bypassed by default only when `permissions.defaultMode` says so. `skipDangerousModePermissionPrompt`
    /// is not a mode: Claude Code sets it once its bypass-mode warning has been accepted ("Whether the user has
    /// accepted the bypass permissions mode dialog", 2.1.280), so this card told everyone who had once accepted that
    /// warning that their prompts were off, while their sessions went on asking.
    ///
    /// Either card carries what the sessions measured (RECORD_PLAN §4, Doctor): how many in the last 60 days ran with
    /// prompts bypassed, by the `permissionMode` Claude Code wrote on their records, and what those sessions asked to run
    /// that is worth a look (T91) — with a button that lists them. A count, not a verdict: nothing here says a command
    /// did harm, and a session with none listed is not called anything.
    static func claudePermissionPosture(_ claude: ClaudeConfig, bypassed: BypassedSessions = BypassedSessions()) -> DoctorFinding? {
        let measured = RecordCopy.bypassDetail(bypassed)
        let open = bypassed.sessions.isEmpty ? [] : [FixAction(label: "Open those sessions",
                                                              kind: .openSessions(ids: bypassed.sessions, label: "Ran with prompts bypassed"))]
        if let bypass = claudeDefaultMode(claude), bypass.mode == "bypassPermissions" {
            return DoctorFinding(id: "safety.claude.bypass", severity: .info, category: .security, agent: .claude,
                                 title: "Permission prompts are bypassed by default",
                                 detail: "permissions.defaultMode is bypassPermissions in \(FS.abbreviate(bypass.file)). Hooks are the only guard rail left; keep them healthy." + (measured.map { " " + $0 } ?? ""),
                                 evidence: [], paths: [bypass.file], fixes: open)
        }
        if let skipped = claude.userSettingsFiles.first(where: { $0.dict.bool("skipDangerousModePermissionPrompt") == true }) {
            return DoctorFinding(id: "safety.claude.bypass-warning", severity: .info, category: .security, agent: .claude,
                                 title: "Bypass mode starts without its warning",
                                 detail: "skipDangerousModePermissionPrompt is on in \(FS.abbreviate(skipped.path)): the bypass-permissions warning was accepted once, so a session started with --dangerously-skip-permissions no longer asks first. Sessions in the default mode still ask before each tool." + (measured.map { " " + $0 } ?? ""),
                                 evidence: [], paths: [skipped.path], fixes: open)
        }
        return nil
    }

    /// A session whose last turn did not finish, with files its edit tools changed still modified or untracked in git.
    ///
    /// Two facts side by side — the agent's record of how the turn ended, git's word on the files now — and no
    /// sentence that joins them: git cannot say whose change a file is, and the card says so. Medium when the turn
    /// ended on a limit or an error, so it reaches *Next up*; low when the person stopped it themselves; never for a
    /// turn that finished. Nothing here touches git: the actions open, reveal and copy.
    static func uncommittedEdits(_ stopped: StoppedWithEdits, now: Date = Date()) -> DoctorFinding {
        var fixes = [FixAction(label: "Open the session", kind: .openSessions(ids: [stopped.session], label: "Stopped with edits uncommitted"))]
        if [.overloaded, .couldNotConnect, .error].contains(stopped.ending.kind), let url = stopped.agent.providerStatusURL {
            fixes.append(FixAction(label: stopped.agent == .antigravity ? "Google Cloud service status" : "Provider service status", kind: .openURL(url: url.absoluteString)))
        }
        if let checkout = stopped.checkout { fixes.append(FixAction(label: "Reveal in Finder", kind: .reveal(path: checkout))) }
        if let line = stopped.resumeLine { fixes.append(FixAction(label: "Copy the resume line", kind: .copyCommand(command: line))) }
        fixes.append(FixAction(label: "Copy a handoff note", kind: .copyHandoffNote(session: stopped.session)))
        return DoctorFinding(id: "\(DoctorFinding.uncommittedEditsPrefix)\(stopped.agent.rawValue).\(stopped.sessionId)",
                             severity: stopped.ending.kind.isPersons ? .low : .medium, category: .hygiene, agent: stopped.agent,
                             title: HandoffCopy.stoppedTitle(stopped), detail: HandoffCopy.stoppedDetail(stopped, now: now),
                             evidence: [], paths: stopped.files, fixes: fixes)
    }

    /// The permission mode Claude Code starts in, and the user-scope file that sets it — the nearer file first,
    /// since `permissions` is merged key by key. nil when neither file sets one.
    static func claudeDefaultMode(_ claude: ClaudeConfig) -> (mode: String, file: String)? {
        for f in claude.userSettingsFiles {
            if let mode = (f.dict["permissions"] as? [String: Any])?["defaultMode"] as? String { return (mode, f.path) }
        }
        return nil
    }

    /// Semantic-version comparison on the dotted numeric prefix ("0.148.0-beta" ≥ "0.120.0").
    static func version(_ v: String, atLeast min: String) -> Bool {
        func parts(_ s: String) -> [Int] { s.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 } }
        let a = parts(v), b = parts(min)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return true
    }

    /// CLAUDE.md and AGENTS.md in the same directory that differ and are not bridged (symlink or `@AGENTS.md` import).
    /// GEMINI.md — which Antigravity reads beside AGENTS.md — is reported as evidence when it also differs. Pure
    /// function; exposed for tests.
    static func driftFindings(files: [InstructionFileRecord]) -> [DoctorFinding] {
        var out: [DoctorFinding] = []
        func normalized(_ path: String) -> String? {
            // CRLF first: Swift matches a line separator by grapheme cluster, so a `split(separator: "\n")`
            // over a CRLF file yields one line and the per-line trim never runs. Two files with the same text
            // and different line endings would then be reported as drifted apart.
            FS.readString(URL(fileURLWithPath: path)).map {
                $0.replacingOccurrences(of: "\r\n", with: "\n")
                    .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
            }
        }
        // Group by directory: project-level files, plus the home-level pair (~/.claude/CLAUDE.md vs ~/.codex/AGENTS.md).
        var pairs: [(claude: InstructionFileRecord, agents: InstructionFileRecord, geminiMd: InstructionFileRecord?, label: String)] = []
        let byProject = Dictionary(grouping: files.filter { $0.projectPath != nil }, by: { $0.projectPath! })
        for (project, group) in byProject {
            let dir = URL(fileURLWithPath: project)
            guard let c = group.first(where: { $0.kind == .claudeMd && URL(fileURLWithPath: $0.path).deletingLastPathComponent().path == dir.path }),
                  let a = group.first(where: { $0.kind == .agentsMd && URL(fileURLWithPath: $0.path).deletingLastPathComponent().path == dir.path }) else { continue }
            pairs.append((c, a, group.first { $0.kind == .geminiMd && URL(fileURLWithPath: $0.path).deletingLastPathComponent().path == dir.path }, FS.abbreviate(project)))
        }
        // At user level the file Codex reads: `~/.codex/AGENTS.override.md` when it has text, and only then `AGENTS.md`,
        // which only Codex reads from there. Paired with an `AGENTS.md` the override shadows, the finding said the agents
        // followed different rules when they did not, and its bridge pointed CLAUDE.md at a file no agent reads.
        let userCodex = files.first { [.agentsOverride, .agentsMd].contains($0.kind) && $0.projectPath == nil && $0.loadedBy.contains(.codex) }
            ?? files.first { $0.kind == .agentsMd && $0.projectPath == nil }
        if let c = files.first(where: { $0.kind == .userClaudeMd }), let a = userCodex {
            pairs.append((c, a, files.first { $0.kind == .userGeminiMd }, "user level"))
        }
        for file in files where file.kind == .geminiMd && file.projectPath != nil {
            let dir = URL(fileURLWithPath: file.path).deletingLastPathComponent()
            let shared = dir.appending(path: "AGENTS.md")
            guard !file.imports.contains(where: { URL(fileURLWithPath: $0, relativeTo: dir).standardizedFileURL.path == shared.path }),
                  let a = normalized(shared.path), let g = normalized(file.path), g != a else { continue }
            out.append(DoctorFinding(id: "drift.gemini.\(file.path)", severity: .info, category: .hygiene, agent: .antigravity,
                title: "GEMINI.md and AGENTS.md differ", detail: "Antigravity reads both files in this folder. Compare them and keep common project instructions in AGENTS.md.",
                evidence: [], paths: [file.path, shared.path], fixes: [FixAction(label: "Open GEMINI.md", kind: .openInEditor(path: file.path)), FixAction(label: "Open AGENTS.md", kind: .openInEditor(path: shared.path))], reclaimBytes: nil))
        }
        for p in pairs {
            let cURL = URL(fileURLWithPath: p.claude.path), aURL = URL(fileURLWithPath: p.agents.path)
            if FS.isSymlink(cURL) || FS.isSymlink(aURL) { continue }
            if p.claude.imports.contains(where: { $0.hasSuffix(aURL.lastPathComponent) || $0.hasSuffix("AGENTS.md") }) { continue }
            guard let ct = normalized(p.claude.path), let at = normalized(p.agents.path), ct != at else { continue }
            let cNewer = (p.claude.modified ?? .distantPast) > (p.agents.modified ?? .distantPast)
            var evidence = ["CLAUDE.md: \(p.claude.lines) lines · ≈\(Format.tokens(p.claude.tokensEstimate)) tok · modified \(Format.date(p.claude.modified)) · read by \(p.claude.loadedBy.map(\.shortName).sorted().joined(separator: ", "))",
                            "AGENTS.md: \(p.agents.lines) lines · ≈\(Format.tokens(p.agents.tokensEstimate)) tok · modified \(Format.date(p.agents.modified)) · read by \(p.agents.loadedBy.map(\.shortName).sorted().joined(separator: ", "))"]
            if let g = p.geminiMd, let gt = normalized(g.path), gt != at { evidence.append("GEMINI.md also differs: \(g.lines) lines · modified \(Format.date(g.modified))") }
            // Claude Code resolves a bare `@AGENTS.md` beside the CLAUDE.md that carries it. The user-level pair
            // lives in two folders (~/.claude and ~/.codex), and a bare import there pointed at a file that
            // does not exist, replacing the user's global instructions with a dangling line.
            let sameDir = cURL.deletingLastPathComponent().path == aURL.deletingLastPathComponent().path
            let importPath = sameDir ? "AGENTS.md" : FS.abbreviate(p.agents.path)
            let bridge = FixAction(label: "Bridge: CLAUDE.md → @\(importPath)", kind: .writeFile(path: p.claude.path, contents: "@\(importPath)\n"), destructive: true)
            out.append(DoctorFinding(id: "drift.\(p.claude.path)", severity: .medium, category: .hygiene, agent: nil,
                                     title: "CLAUDE.md and AGENTS.md have drifted apart (\(p.label))",
                                     detail: "The two instruction files differ, and neither imports or links the other, so Claude Code and Codex/Cursor/Copilot follow different rules in the same folder (anthropics/claude-code#6235). \(cNewer ? "CLAUDE.md is the newer file." : "AGENTS.md is the newer file.") The bridge replaces CLAUDE.md with a single `@\(importPath)` import line (Claude Code resolves it; a backup is written first), so one file serves every agent. Merge the differences into AGENTS.md before applying it.",
                                     evidence: evidence, paths: [p.claude.path, p.agents.path],
                                     fixes: [FixAction(label: "Open CLAUDE.md", kind: .openInEditor(path: p.claude.path)), FixAction(label: "Open AGENTS.md", kind: .openInEditor(path: p.agents.path)), bridge], reclaimBytes: nil))
        }
        return out
    }

    private func disableFix(_ s: MCPServerRecord, claude: ClaudeConfig) -> [FixAction] {
        switch s.agent {
        case .claude where s.scope == .plugin:
            // A plugin's servers follow the plugin's own switch; `disabledMcpjsonServers` does not reach them.
            return []
        case .claude where s.sourceFile.hasSuffix(".mcp.json"):
            guard let project = s.projectPath else { return [] }
            return [FixAction(label: "Disable in this project", kind: .claudeMCPDisabled(settingsFile: project + "/.claude/settings.local.json", key: "disabledMcpjsonServers", name: s.name, disabled: true), projectPath: project)]
        case .claude:
            // A user- or local-scope server is disabled with `/mcp disable`, which Claude Code records in the
            // project's entry in `~/.claude.json` — a file Herdway reads and never writes. The settings-file key
            // this used to write is one Claude Code never reads (`ClaudeProjectMCPSwitches`), so the fix changed
            // nothing and reported success. What is offered instead is the command that does work, to run in
            // the project the server should stop in.
            return [FixAction(label: "Copy /mcp disable command", kind: .copyCommand(command: "/mcp disable \(s.name)"))]
        case .codex where s.scope == .user:
            return [FixAction(label: "Disable server (enabled = false)", kind: .codexMCPEnabled(name: s.name, enabled: false))]
        default: return []
        }
    }
}
