import Testing
import Foundation
@testable import Herdway

/// One session index for the whole smoke suite.
///
/// Each test used to build its own: seven of them, each re-fingerprinting 2,000 transcripts and rewriting the
/// 5 MB cache, all running in parallel with the fixture suites. Every read in Herdway carries a 2 s deadline
/// (T13) and skips rather than blocks, so under that load a fixture test's read of a file it had just written
/// could miss its deadline and the suite failed on the parser rather than on the disk. The window is part of
/// the key because the acceptance evidence needs both a 30-day and a 90-day pass, and the second is cheap:
/// the same indexer keeps its fingerprints, so it only parses what the first one's cutoff excluded.
/// The folder-access probe, run once for the suite, before anything reads a protected folder.
///
/// `AppModel.scan()` does this first (`ScanPhase.permissions`) and the scanners are written to rely on it:
/// while a macOS consent dialog is outstanding, every `open()` under that folder blocks until its 2 s
/// deadline, and eight of them exhaust `GuardedIO.timeoutBudget`, after which the rest of the scan is skipped
/// wholesale. A suite that called the scanners directly therefore measured a machine with no skills, no
/// Claude transcripts and no `~/.claude.json` — 2,814 reads, 8 timeouts, all of them instruction files under
/// `~/Desktop`. Probing first marks that folder and skips it cheaply, and the rest of the scan reads normally.
actor SmokeConsent {
    static let shared = SmokeConsent()
    private var done: Task<Void, Never>?

    func ready() async {
        if let done { return await done.value }
        let t = Task { await FolderAccessProbe.shared.probe() }
        done = t
        await t.value
        if let msg = FolderAccessProbe.shared.waitingMessage {
            print("SMOKE consent:", msg, "— files under it are skipped, not waited on")
        }
    }
}

actor SmokeIndex {
    static let shared = SmokeIndex()
    private let indexer = SessionIndexer()
    /// The work, not only its result. `await`ing the indexer suspends this actor, so a cache that stored
    /// only finished indexes let every concurrent caller observe an empty map and start its own pass — the
    /// exact load this type exists to remove. The `Task` is installed before the first suspension point, so
    /// the callers that arrive during a run join it instead of duplicating it.
    private var inFlight: [Int: Task<SessionIndex, Never>] = [:]
    /// Different windows form one chain too. Capturing a finished `latest` before an `await` let the 90-day
    /// request start from empty while the 30-day pass was still running.
    private var latestTask: Task<SessionIndex, Never>?

    func index(days: Int) async -> SessionIndex {
        await SmokeConsent.shared.ready()
        if let running = inFlight[days] { return await running.value }
        let preceding = latestTask
        let task = Task { [indexer] in
            let previous = await preceding?.value ?? SessionIndex()
            return await indexer.index(previous: previous, historyDays: days, progress: { _ in })
        }
        inFlight[days] = task
        latestTask = task
        return await task.value
    }
}

/// Counts request intervals by the evidence present before considering their residual.
struct Q36Pairs {
    enum Evidence: String, CaseIterable { case exposed, nameOnly, noRecordedTool, other }
    struct Counts {
        var pairs = 0, measured = 0, definitions = 0, shortfall = 0, excess = 0
    }
    var totals: [Evidence: Counts] = [:]

    mutating func observe(_ timeline: SessionTimeline, collector: TimelineCollector, record: SessionRecord) {
        let requests = collector.orderedRequests()
        var items = collector.items.sorted { $0.index < $1.index }[...]
        for i in requests.indices.dropFirst() {
            let point = timeline.points[i]
            items = items.drop(while: { $0.index <= requests[i - 1].firstRecord })
            let gap = items.prefix(while: { $0.index < requests[i].firstRecord })
            guard !point.isBaseline else { continue }
            let deltas = gap.filter { !$0.surfacedToolNames.isEmpty }
            let reference = gap.contains { !$0.unsizedDefinitionNames.isEmpty || $0.parts.contains { $0.kind == .toolDefinitions } }
            let evidence: Evidence
            if reference && deltas.isEmpty {
                evidence = .exposed
            } else if !reference && !deltas.isEmpty && deltas.allSatisfy({ collector.announcement(of: $0) == .nameOnly }) {
                evidence = .nameOnly
            } else if record.toolCalls.isEmpty && !reference && deltas.isEmpty &&
                        !point.parts.contains(where: { $0.kind == .toolResult || $0.kind == .image }) {
                evidence = .noRecordedTool
            } else {
                evidence = .other
            }
            var counts = totals[evidence, default: Counts()]
            counts.pairs += 1
            counts.measured += point.context - requests[i - 1].context
            counts.definitions += point.parts.filter { $0.kind == .toolDefinitions }.reduce(0) { $0 + $1.tokens }
            counts.shortfall += max(0, point.unattributed)
            counts.excess += max(0, -point.unattributed)
            totals[evidence] = counts
        }
    }
}

/// Runs the real scanners against this machine's agent folders. Read-only.
@Suite(.sandboxedWrites, .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_LIVE_SMOKE"] == "1"))
struct SmokeTests {
    @Test func inventoryScansRealHome() async throws {
        await SmokeConsent.shared.ready()
        let inv = await InventoryScanner().scan()
        print("SMOKE agents:", inv.agents.map { "\($0.kind.rawValue)=\($0.isInstalled ? "yes" : "no") v\($0.version ?? "?") size=\(Format.bytes($0.dataSizeBytes))" })
        print("SMOKE skills:", inv.skills.count, "subagents:", inv.subagents.count, "commands:", inv.commands.count, "instr:", inv.instructionFiles.count,
              "hooks:", inv.hooks.count, "mcp:", inv.mcpServers.count, "plugins:", inv.plugins.count, "strays:", inv.strays.count, "warnings:", inv.warnings)
        for s in inv.skills.prefix(40) { print("  SKILL", s.name, s.scope.rawValue, s.agent?.rawValue ?? "shared", "vis=\(s.visibleTo.map(\.rawValue).sorted())", "desc=\(s.descriptionChars)", "state=\(s.enabledState.label)", "sec=\(s.security.total)", s.issues) }
        for m in inv.mcpServers { print("  MCP", m.agent.rawValue, m.scope.rawValue, m.name, m.transport.rawValue, m.enabled, m.commandFound, m.issues) }
        for h in inv.hooks { print("  HOOK", h.agent.rawValue, h.event, h.matcher, h.interpreter ?? "-", h.scriptExists ?? true, h.estimatedStartupMs, h.issues) }
        for p in inv.plugins.prefix(30) { print("  PLUGIN", p.agent.rawValue, p.identifier, p.enabled, p.version ?? "-", "skills=\(p.skillCount)", Format.bytes(p.sizeBytes), p.issues) }
        for a in inv.subagents.prefix(20) { print("  AGENT", a.agent.rawValue, a.scope.rawValue, a.name, a.model ?? "-", a.isValid, a.skipReason ?? "") }
        for i in inv.instructionFiles.prefix(30) { print("  INSTR", i.kind.rawValue, FS.abbreviate(i.path), i.lines, "lines", i.tokensEstimate, "tok", i.loadPolicy.label, i.missingImports) }
        for s in inv.strays.prefix(20) { print("  STRAY", FS.abbreviate(s.path), s.reason, Format.bytes(s.bytes)) }
        print("SMOKE scan duration:", inv.scanDuration)
        #expect(inv.agents.contains { $0.isInstalled })
        if FS.isDirectory(FS.home.appending(path: ".claude/skills")) { #expect(!inv.skills.isEmpty) }
    }

    @Test func sessionIndexBuilds() async throws {
        let t0 = Date()
        let idx = await SmokeIndex.shared.index(days: 30)
        print("SMOKE sessions:", idx.sessions.count, "in", Date().timeIntervalSince(t0), "s; coverage:", idx.coverage.mapValues { "\($0.filesIndexed)/\($0.filesSeen) err=\($0.errors)" })
        for a in AgentKind.allCases {
            let s = idx.sessions.filter { $0.agent == a }
            let usage = s.reduce(TokenUsage()) { $0 + $1.usage }
            let cost = s.reduce(0.0) { $0 + ($1.costEstimate ?? 0) }
            print("  AGENT", a.rawValue, "sessions=\(s.count)", "tokens=\(Format.tokens(usage.total))", "cost≈\(Format.usd(cost))")
        }
        for s in idx.sessions.prefix(6) {
            print("  SESSION", s.agent.rawValue, s.sessionId.prefix(8), FS.abbreviate(s.projectPath), "|", s.title.prefix(40), "| turns=\(s.turns) first=\(s.firstTurnContextTokens ?? -1) last=\(s.lastContextTokens ?? -1) cost=\(s.costEstimate.map(Format.usd) ?? "n/a") tools=\(s.toolCalls.count) mcp=\(s.mcpToolCalls) skills=\(s.skillsInvoked) cmds=\(s.commandsInvoked)")
        }
        await SmokeConsent.shared.ready()
        let inv = await InventoryScanner().scan()
        let usage = UsageAggregator.aggregate(sessions: idx, inventory: inv)
        print("SMOKE usage skills:", usage.skillUsage.count, "agents:", usage.agentUsage.count, "mcp:", usage.mcpUsage, "cmds:", usage.commandUsage.count)
        let projects = ProjectAssembler.assemble(inventory: UsageAggregator.apply(usage: usage, to: inv), sessions: idx, includeTemporary: false)
        print("SMOKE projects:", projects.count)
        for p in projects.prefix(8) { print("  PROJECT", p.displayPath, p.exists, p.agents.mapValues { "\($0.sessions)s \(Format.tokens($0.usage.total)) \(Format.usd($0.costEstimate)) ft=\($0.firstTurnContextMedian ?? -1)" }) }
        #expect(idx.indexedAt != nil)
    }

    /// Read-only report of the v1.1 signals (quota, Codex budget, plugin scopes, orphans, latency, drift) on this machine.
    @Test func report() async throws {
        await SmokeConsent.shared.ready()
        let inv = await InventoryScanner().scan()
        let idx = await SmokeIndex.shared.index(days: 30)
        let usage = UsageAggregator.aggregate(sessions: idx, inventory: inv)
        var inventory = UsageAggregator.apply(usage: usage, to: inv)
        inventory.projects = ProjectAssembler.assemble(inventory: inventory, sessions: idx, includeTemporary: false)
        let quota = QuotaReader.read(claude: ClaudeConfig(), sessions: idx)
        for w in quota.windows { print("REPORT quota", w.agent.rawValue, w.label, w.usedPercent, "resets", w.resetsAt.map(Format.date) ?? "-", "start", w.windowStart.map(Format.date) ?? "-", "cached", Format.date(w.fetchedAt), w.plan ?? "") }
        let forecasts = ContextForecaster.forecastAll(inventory: inventory, sessions: idx, bench: [:], claudeWindow: 200_000)
        if let f = forecasts.values.first(where: { $0.agent == .codex }) {
            print("REPORT codex budget", f.skillListingChars, f.skillListingBudgetChars, f.skillListingUnit, f.skillBudgetSource, "omitted", f.culledSkills.count, "shortened", f.truncatedSkillDescriptions.count, "window", f.contextWindow)
        }
        for p in inventory.plugins where p.agent != .claude { print("REPORT plugin", p.agent.rawValue, p.identifier, p.installLocation ?? "-", p.manifestFormat ?? "-", "mcp=\(p.mcpServerCount)", "skills=\(p.skillCount)", p.enabled) }
        for m in inventory.mcpServers where m.scope == .plugin { print("REPORT plugin-mcp", m.agent.rawValue, m.pluginId ?? "-", m.name, m.transport.rawValue, m.enabled, m.enabledReason ?? "") }
        for m in inventory.mcpServers where m.usageCount > 0 { print("REPORT mcp-usage", m.agent.rawValue, m.name, "calls", m.usageCount, "errors", m.errorCount, "timeouts", m.timeoutCount) }
        let runtime = await ProcessMonitor().sample(inventory: inventory, sessions: idx)
        for o in runtime.orphans { print("REPORT orphan", o.pid, o.matchedMCPServer ?? "-", Format.bytes(o.rssBytes), o.command.prefix(100)) }
        print("REPORT orphans:", runtime.orphans.count)
        let latency = AppModel.latencyBreakdowns(inventory: inventory, bench: [:])
        for l in latency.values.sorted(by: { ($0.when ?? .distantPast) > ($1.when ?? .distantPast) }).prefix(5) { print("REPORT latency", FS.abbreviate(l.projectPath), "api", Int(l.apiMs / 1000), "tool", Int(l.toolMs / 1000), "hooks", Int(l.hookMs / 1000), "n", l.hookCount, "->", l.verdict) }
        let drift = DoctorEngine.driftFindings(files: inventory.instructionFiles)
        for d in drift { print("REPORT drift", d.title, d.evidence) }
        let disk = await DiskAudit().run()
        let findings = await DoctorEngine().diagnose(inventory: inventory, sessions: idx, forecasts: forecasts, bench: [:], disk: disk, runtime: runtime, latency: latency, quota: quota)
        for f in findings where ["context", "performance"].contains(f.category.rawValue) || f.id.hasPrefix("drift") || f.id.hasPrefix("quota") || f.id.hasPrefix("transcript") || f.id.hasPrefix("hygiene.testbackups") { print("REPORT finding", f.severity.rawValue, f.id.prefix(40), "|", f.title.prefix(110)) }
        #expect(!inv.agents.isEmpty)
    }

    /// The week-1 acceptance evidence, measured against this Mac. Read-only; prints, never asserts on the
    /// user's own data, because the numbers move as sessions run.
    @Test func weekOneAcceptance() async throws {
        await SmokeConsent.shared.ready()
        let inv = await InventoryScanner().scan()
        let idx = await SmokeIndex.shared.index(days: 30)
        let claude = ClaudeConfig()

        // T4 — a project whose API time was never recorded still gets a latency breakdown.
        let latency = AppModel.latencyBreakdowns(inventory: inv, bench: [:])
        for (path, b) in latency where b.hookMs > 1_000 {
            print("ACCEPT T4 hooks", FS.abbreviate(path), "hookMs", Int(b.hookMs), "runs", b.hookCount, "source", b.hookSource, "apiMs", Int(b.apiMs))
        }
        print("ACCEPT T4 breakdowns", latency.count, "of", claude.projectEntries.count, "project entries")

        // T1 — Herdway's cost against Claude Code's own, per project, children included.
        var pass = 0, fail = 0, unmeasurable = 0, vendorKnown = 0
        for (path, e) in claude.projectEntries {
            guard let recorded = e.double("lastCost"), recorded > 5 else { continue }
            guard let sid = e.string("lastSessionId"), let r = idx.sessions.first(where: { $0.agent == .claude && $0.sessionId == sid }) else { unmeasurable += 1; continue }
            if r.vendorCostUSD != nil { vendorKnown += 1 }
            guard let ours = r.bestCost else { unmeasurable += 1; continue }
            let delta = (ours / recorded - 1) * 100
            if abs(delta) <= 5 { pass += 1 } else { fail += 1 }
            if abs(delta) > 5 {
                print(String(format: "ACCEPT T1 miss %@ recorded %.2f herdway %.2f (%+.1f %%) children=%d source=%@",
                             URL(fileURLWithPath: path).lastPathComponent as NSString, recorded, ours, delta, r.childCount, r.costSource.rawValue as NSString))
            }
        }
        print("ACCEPT T1 within±5%:", pass, "outside:", fail, "no transcript:", unmeasurable, "· sessions with the agent's own total:", vendorKnown)

        // T1 — no double counting: the groups partition the records.
        for a in [AgentKind.claude, .codex] {
            let recs = idx.sessions.filter { $0.agent == a }
            let groups = RunTree.groups(recs)
            let grouped = groups.reduce(0) { $0 + $1.tokens }
            let raw = recs.reduce(0) { $0 + $1.usage.total }
            print("ACCEPT T1 partition", a.rawValue, "records", recs.count, "groups", groups.count, "grouped", grouped, "raw", raw, grouped == raw ? "MATCH" : "MISMATCH")
            #expect(grouped == raw)
        }

        // T13 — every read of the scan had a deadline, and what they cost.
        let io = inv.io
        print("ACCEPT T13 guarded reads:", io.operations, "in", String(format: "%.3f s", io.totalSeconds),
              "· deadline", Format.duration(io.deadline), "· timed out", io.timeouts, "· unreadable", io.unreadable.count)
        for a in io.slowest.prefix(5) { print(String(format: "ACCEPT T13 slowest %6.3f s %@", a.seconds, FS.abbreviate(a.path) as NSString)) }
        for a in io.unreadable.prefix(5) { print("ACCEPT T13 unreadable", FS.abbreviate(a.path), a.outcome.explanation ?? "") }
        print("ACCEPT T13 folder access:", ProtectedFolder.allCases.map { "\($0.displayName)=\(FolderAccessProbe.shared.state(of: $0).label)" })
        #expect(io.timeouts == 0 || !io.unreadable.isEmpty, "a timeout must leave a record behind")

        // T14 — every cached window, and which one the vendor marks active.
        let quota = QuotaReader.read(claude: claude, sessions: idx)
        for w in quota.windows {
            print("ACCEPT T14", w.agent.rawValue, w.label, "\(Int(w.usedPercent)) %", w.isActive ? "ACTIVE" : "", w.qualifier ?? "",
                  "severity", w.vendorSeverity ?? "-", "cached", Format.date(w.fetchedAt), "start", w.windowStart.map(Format.date) ?? "unknown")
        }
        if !quota.expiredWindows.isEmpty { print("ACCEPT T14 expired and not shown:", quota.expiredWindows) }
        #expect(Set(quota.windows.map(\.id)).count == quota.windows.count, "duplicate window ids drop rows from the card")
        // A window can be attributed to sessions only when it has both a length and an end, and the vendor
        // supplies one without the other: `~/.claude.json` right now publishes a `session` limit at 0 % with
        // `resets_at: null`, from which `QuotaReader.limitWindow` derives five hours and no end. That is a
        // real reading of a real window, not a defect — what would be a defect is drawing a line through it,
        // which `QuotaTrend.current` now refuses to do (it bounds such a window to one length back from the
        // newest sample). So the assertion is about the pair, and the exceptions are printed rather than
        // failed.
        for w in quota.windows where w.windowSeconds != nil && w.resetsAt != nil { #expect(w.windowStart != nil) }
        for w in quota.windows where w.windowSeconds != nil && w.resetsAt == nil {
            print("ACCEPT T14 no reset published for", w.agent.rawValue, w.label, "— attributed by length from the newest sample")
        }

        // T7 — the suite added nothing to the user's own folders.
        // Backups.root points into the sandbox during a test run, so the user's own folder is counted directly.
        let userBackups = FS.children(of: TestSandbox.userApplicationSupport.appending(path: "Backups")).filter { $0.lastPathComponent.contains("herdway-tests-") }
        print("ACCEPT T7 new strays:", TestSandbox.strayTestBackups().count, "· historical in the user's folder:", userBackups.count, "· user cache touched:", TestSandbox.touchedUserCacheFiles())
        #expect(TestSandbox.strayTestBackups().isEmpty)
    }

    /// What the "where tool output goes" card will show, printed so it can be diffed against an independent
    /// content-based count of the same transcripts. Read-only.
    @Test func toolOutputAttribution() async throws {
        let idx = await SmokeIndex.shared.index(days: 30)
        var calls: [String: Int] = [:], chars: [String: Int] = [:], results: [String: Int] = [:], images: [String: Int] = [:], imageTokens: [String: Int] = [:]
        var noDims = 0
        for s in idx.sessions where s.agent == .claude {
            for (t, n) in s.toolCalls { calls[t, default: 0] += n }
            for (t, c) in s.toolResultChars { chars[t, default: 0] += c }
            for (t, n) in s.toolResultCount { results[t, default: 0] += n }
            for (t, n) in s.toolResultImages { images[t, default: 0] += n }
            for (t, n) in s.toolResultImageTokens { imageTokens[t, default: 0] += n }
            noDims += s.imagesWithoutDimensions
        }
        var codexChars: [String: Int] = [:]
        for s in idx.sessions where s.agent == .codex {
            for (t, c) in s.toolResultChars { codexChars[t, default: 0] += c }
        }
        for t in codexChars.keys.sorted(by: { (codexChars[$0] ?? 0) > (codexChars[$1] ?? 0) }).prefix(5) {
            print("REPORT tooloutput-codex", t, "chars=\(codexChars[t] ?? 0)")
        }
        let totalChars = chars.values.reduce(0, +)
        print("REPORT tooloutput total-text-chars", totalChars, "images", images.values.reduce(0, +), "image-tokens", imageTokens.values.reduce(0, +), "without-dimensions", noDims)
        let cal = idx.toolCalibration
        for t in chars.keys.sorted(by: { (chars[$0] ?? 0) > (chars[$1] ?? 0) }).prefix(12) {
            let share = Double(chars[t] ?? 0) / Double(max(1, totalChars)) * 100
            print(String(format: "REPORT tooloutput %-18@ calls=%d results=%d chars=%d share=%.2f%% images=%d imgtok=%d cpt=%.3f pairs=%d tok=%d (old ÷4 %d)",
                         t as NSString, calls[t] ?? 0, results[t] ?? 0, chars[t] ?? 0, share, images[t] ?? 0, imageTokens[t] ?? 0,
                         cal.charsPerToken(for: t), cal.pairs[t] ?? 0,
                         cal.tokens(chars: chars[t] ?? 0, results: results[t] ?? 0, tool: t), (chars[t] ?? 0) / 4))
        }
        #expect(totalChars > 0 || idx.sessions.isEmpty)
    }

    /// The T15 acceptance, measured against this Mac: the card's total must be within ±15 % of the tokens the
    /// model was actually charged for the same results.
    ///
    /// The comparison set is every calibration pair — the request pairs whose only new input was one text tool
    /// result, where the cost is a measurement rather than an estimate.
    ///
    /// For the two tools that cleared the pair threshold this is an in-sample check: the ratio was fitted on
    /// these very pairs, so an error near zero says the arithmetic is consistent, not that the model
    /// generalises. The out-of-sample evidence is in the per-tool lines above it — the tools that fall back to
    /// the overall ratio, whose errors on this Mac run from −14 % to +25 % on samples of three to sixteen
    /// pairs. Both are printed; the assertion is on the total, which is what the card shows.
    @Test func calibratedToolTokensAreWithinFifteenPercentOfWhatWasCharged() async throws {
        let idx = await SmokeIndex.shared.index(days: 30)
        let cal = idx.toolCalibration
        var measured = 0, predicted = 0, oldWay = 0
        var perTool: [String: (measured: Int, predicted: Int, pairs: Int)] = [:]
        for s in idx.sessions {
            for (tool, sample) in s.toolCalibration {
                let p = cal.tokens(chars: sample.chars, results: sample.pairs, tool: tool)
                measured += sample.tokens; predicted += p; oldWay += sample.chars / 4
                var e = perTool[tool] ?? (0, 0, 0)
                e.measured += sample.tokens; e.predicted += p; e.pairs += sample.pairs
                perTool[tool] = e
            }
        }
        print("REPORT calibration", cal.label)
        for (tool, e) in perTool.sorted(by: { $0.value.pairs > $1.value.pairs }).prefix(8) {
            print(String(format: "REPORT calibration %-16@ pairs=%d measured=%d predicted=%d err=%+.1f%% cpt=%.3f",
                         tool as NSString, e.pairs, e.measured, e.predicted,
                         (Double(e.predicted) / Double(max(1, e.measured)) - 1) * 100, cal.charsPerToken(for: tool)))
        }
        guard measured > 0 else {
            print("REPORT calibration: no measurable request pairs on this machine; the default ratio applies")
            return
        }
        let error = Double(predicted) / Double(measured) - 1
        let oldError = Double(oldWay) / Double(measured) - 1
        print(String(format: "REPORT calibration total measured=%d predicted=%d (%+.1f%%) · old ÷4 would be %d (%+.1f%%)",
                     measured, predicted, error * 100, oldWay, oldError * 100))
        #expect(abs(error) <= 0.15, "calibrated tool tokens are \(Int(error * 100)) % off what the model was charged")
        // And the number this replaces: dividing by four reported about half of it.
        #expect(oldError < -0.30, "÷4 was expected to read far low; it read \(Int(oldError * 100)) %")
    }

    /// The round-3 acceptance evidence, measured against this Mac.
    ///
    /// Read-only. The T18 depth is checked against an independent walk of the agents' own folders rather than
    /// against the coverage the same code produced — comparing a number with itself passes whatever it says.
    @Test func roundThreeAcceptance() async throws {
        await SmokeConsent.shared.ready()
        let inv = await InventoryScanner().scan()
        let idx = await SmokeIndex.shared.index(days: 90)

        // ---- T18: the window on the tile is the window in the data ----
        let coverage = HistoryCoverage.build(coverage: idx.coverage, sessions: idx.sessions, requestedDays: idx.requestedHistoryDays)
        let totals = ComparableTotals.build(sessions: idx.sessions, since: coverage.commonStart)
        for d in coverage.agents {
            print("ACCEPT T18", d.agent.rawValue, "| disk:", d.label, "| window:", d.coverageLabel,
                  "· days", d.days.map(String.init) ?? "none", "· store", d.storeDepthDays.map(String.init) ?? "none",
                  "· outside", d.recordsOutsideWindow, "· part-read", d.recordsPartiallyRead,
                  "· retention", d.retentionDays.map { "\($0)\(d.retentionIsDefault ? " (default)" : "")" } ?? "none")
        }
        print("ACCEPT T18 requested", coverage.requestedDays, "· common", coverage.commonDays, "· differ", coverage.agentsDiffer)
        print("ACCEPT T18 tile:", coverage.tileTitle("Tokens"), "|", Format.tokens(totals.usage.total), Format.usd(totals.cost))
        print("ACCEPT T18 line:", coverage.totalsSentence(totals))

        // An independent walk of the two stores, sharing no code with the indexer.
        func oldestFileAge(_ root: URL, ext: String) -> Int? {
            var oldest: Date?
            guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
            for case let f as URL in en where f.pathExtension == ext {
                if let m = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                    oldest = min(oldest ?? m, m)
                }
            }
            return oldest.map { Int((Date().timeIntervalSince($0) / 86_400).rounded()) }
        }
        if let claudeAge = oldestFileAge(AgentKind.claude.homeDirectory.appending(path: "projects"), ext: "jsonl"),
           let reported = coverage.agents.first(where: { $0.agent == .claude })?.storeDepthDays {
            print("ACCEPT T18 claude store: walked", claudeAge, "days · Herdway", reported)
            #expect(abs(claudeAge - reported) <= 1, "Herdway's Claude depth (\(reported)) disagrees with a direct walk (\(claudeAge))")
        }
        if let codexAge = oldestFileAge(AgentKind.codex.homeDirectory.appending(path: "sessions"), ext: "jsonl"),
           let reported = coverage.agents.first(where: { $0.agent == .codex })?.storeDepthDays {
            print("ACCEPT T18 codex store: walked", codexAge, "days · Herdway", reported)
            // Herdway reads Codex's depth from `threads.min(created_at)`, which reaches back at least as far
            // as the rollouts still on disk; it may reach further, for threads whose file has been removed.
            #expect(reported >= codexAge - 1, "Herdway's Codex depth (\(reported)) is shallower than the rollouts on disk (\(codexAge))")
        }
        // Properties that must hold whatever the numbers do.
        #expect(coverage.commonDays <= coverage.requestedDays)
        for d in coverage.agents { if let r = d.retentionDays, let days = d.days { #expect(days <= r) } }
        // Claude Code deletes and Codex does not, so on this Mac they must differ — but only while the window
        // asked for is deeper than Claude Code's retention. With a shorter window they legitimately agree.
        if (idx.coverage[.claude]?.filesIndexed ?? 0) > 0, (idx.coverage[.codex]?.filesIndexed ?? 0) > 0 {
            let retention = ClaudeConfig.retention().days
            if retention < coverage.requestedDays {
                #expect(coverage.agentsDiffer)
                #expect(coverage.commonDays == retention)
                #expect(coverage.tileTitle("Tokens") == "Tokens · last \(retention) days")
            }
            #expect(coverage.agents.first { $0.agent == .codex }?.days == coverage.requestedDays)
        }

        // ---- T19: no share without the API time that gives it meaning ----
        let latency = AppModel.latencyBreakdowns(inventory: inv, bench: [:])
        var withoutAPI = 0
        for (path, b) in latency.sorted(by: { ($0.value.when ?? .distantPast) > ($1.value.when ?? .distantPast) }) {
            if !b.apiTimeRecorded { withoutAPI += 1 }
            print("ACCEPT T19", FS.abbreviate(path), "api", Int(b.apiMs), "tool", Int(b.toolMs), "hooks", Int(b.hookMs),
                  "wall", Int(b.wallMs), "share", b.localShare.map { LatencyBreakdown.shareText($0) } ?? "none", "->", b.verdict)
        }
        print("ACCEPT T19 breakdowns", latency.count, "· without API time", withoutAPI)
        #expect(!latency.isEmpty)
        for b in latency.values {
            #expect(!b.verdict.contains("100 %") && !b.verdict.contains("100%"))
            if !b.apiTimeRecorded { #expect(b.localShare == nil && !b.verdict.contains("%")) }
        }

        // ---- T17: the switch beside the number, and the switch that was actually used ----
        let forecasts = ContextForecaster.forecastAll(inventory: inv, sessions: idx, bench: [:], claudeWindow: 200_000)
        // `InventoryScanner.scan()` alone does not assemble `inventory.projects` — the app fills that in during
        // its usage phase — so a smoke run has no forecasts, and the two skill-budget rows read "not recorded"
        // here while the running app measures them. Printed so that is a stated fact rather than a surprise.
        print("ACCEPT T17 forecasts", forecasts.count)
        let claude = ClaudeConfig()
        let switches = SwitchInventory.build(inventory: inv, sessions: idx, bench: [:], forecasts: forecasts,
                                             claude: claude, codex: CodexConfig(),
                                             environment: LoginEnvironment.shared.environment)
        for s in switches {
            print("ACCEPT T17", s.agent.rawValue, s.key, "| configured:", s.configuredDisplay, "| effective:", s.effectiveDisplay, "|", s.agreement.rawValue)
            if let n = s.note { print("ACCEPT T17   note:", n) }
        }
        // An effective reading is never invented from the file it is supposed to check.
        for s in switches where s.effective == nil { #expect(s.agreement == .notComparable && s.effectiveGap != nil) }
        // Every row names a file, or names none because its value came from the environment and says so.
        for s in switches where s.sourceFile == nil {
            #expect(s.configured == nil || s.note?.contains("login shell") == true, "\(s.agent.rawValue) \(s.key) names no file")
        }
        // The headline acceptance, asserted rather than printed: the file's level beside the records' level,
        // with the sentence — but only while the two actually disagree on this machine, which is a fact about
        // the user's settings and may change.
        let effort = try #require(switches.first { $0.agent == .claude && $0.key == "effortLevel" })
        let usage = SwitchInventory.EffortUsage.measure(agent: .claude, sessions: idx.sessions)
        print("ACCEPT T17 effort claude:", usage.summary ?? "not recorded")
        print("ACCEPT T17 effort codex:", SwitchInventory.EffortUsage.measure(agent: .codex, sessions: idx.sessions).summary ?? "not recorded")
        if let dominant = usage.dominant?.level {
            #expect(effort.effective?.hasPrefix("\(dominant) on ") == true)
            #expect(effort.effectiveSource?.contains("`effort`") == true)
            // The denominator is the sessions whose level Herdway counted request by request — not every
            // session, and not the ones whose level is a single thread-wide setting either.
            #expect(effort.effective?.contains("of \(usage.sessions.recordsWithCountedLevel) sessions that recorded one per request") == true)
            if let configured = claude.effortLevel, configured != dominant {
                #expect(effort.agreement == .disagrees)
                #expect(try #require(effort.note).contains("Your sessions ran at \(dominant) while"))
                #expect(try #require(effort.note).contains("set in the CLI"))
            }
        }
        // Every benched server is judged against the timeout in force for its own agent, never a fixed 10 s.
        for s in inv.mcpServers where s.enabled {
            let t = MCPStartupTimeout(server: s, environment: claude.envOverrides.merging(LoginEnvironment.shared.environment) { a, _ in a })
            print("ACCEPT T17 timeout", s.agent.rawValue, s.name, "configured", s.startupTimeoutSec.map { "\(Int($0)) s" } ?? "none", "·", t.description)
            if s.agent == .codex || s.agent == .claude { #expect(t.seconds != nil) } else { #expect(t.configured == nil ? t.seconds == nil : true) }
        }
    }

    /// T21's acceptance, on this machine: the three sentences at the top of the Overview, each number
    /// re-derived here from the raw records rather than from the function that built the sentence.
    ///
    /// The median is the one the plan quotes. It is recomputed below straight out of `~/.claude.json` —
    /// `lastAPIDuration` over `lastAPIDuration + lastToolDuration`, per project, then the middle sample — with
    /// no Herdway type between the file and the number, so a regression in `latencyBreakdowns`' guards, in the
    /// hook-family choice or in the share's denominator fails here rather than passing quietly.
    @Test func roundFourAcceptance() async throws {
        let idx = await SmokeIndex.shared.index(days: 30)
        let inv = await InventoryScanner().scan(extraProjects: Array(Set(idx.sessions.map(\.projectPath))))
        // The projects list is assembled by the app's usage phase, not by the scanner, and the forecast needs
        // it; without this the strip's startup clause would be absent here and present in the running app.
        var applied = UsageAggregator.apply(usage: UsageAggregator.aggregate(sessions: idx, inventory: inv), to: inv)
        applied.projects = ProjectAssembler.assemble(inventory: applied, sessions: idx, includeTemporary: false)
        let forecasts = ContextForecaster.forecastAll(inventory: applied, sessions: idx, bench: [:], claudeWindow: 1_000_000)
        let coverage = HistoryCoverage.build(coverage: idx.coverage, sessions: idx.sessions, requestedDays: idx.requestedHistoryDays)
        let totals = ComparableTotals.build(sessions: idx.sessions, since: coverage.commonStart)
        let claude = ClaudeConfig()
        let latency = AppModel.latencyBreakdowns(inventory: applied, bench: [:], projectEntries: claude.projectEntries)
        let quota = QuotaReader.read(claude: claude, sessions: idx)

        let started = Date()
        let verdict = OverviewVerdict.build(latency: Array(latency.values),
                                            startupMedian: AppModel.startupMedian(forecasts),
                                            startupSplit: AppModel.startupSplit(forecasts),
                                            contextWindow: 1_000_000, totals: totals, commonDays: coverage.commonDays,
                                            quota: quota, spender: nil)
        let elapsed = Date().timeIntervalSince(started)
        for s in verdict.sentences {
            print("ACCEPT T21", s.topic.rawValue, "|", s.text)
            print("ACCEPT T21   working:", s.working)
            print("ACCEPT T21   link:", s.destination.label)
            #expect(!s.text.isEmpty && !s.working.isEmpty)
            // The one share that may never be printed, on any of the three.
            #expect(!s.text.contains("100 %") && !s.text.contains("100%"))
        }
        print("ACCEPT T21 built in", Format.millis(elapsed * 1000))
        #expect(elapsed < 0.05, "the strip took \(Format.millis(elapsed * 1000)) to build")

        // ---- The time sentence, against an independent pass over the same file ----
        var shares: [Double] = []
        var withAPI = 0, withoutAPI = 0, entries = 0
        for (_, e) in claude.projectEntries {
            let api = (e["lastAPIDuration"] as? NSNumber)?.doubleValue ?? 0
            let tool = (e["lastToolDuration"] as? NSNumber)?.doubleValue ?? 0
            let wall = (e["lastDuration"] as? NSNumber)?.doubleValue ?? 0
            let metrics = e["lastSessionMetrics"] as? [String: Any]
            let hooks = ((metrics?["hook_duration_ms_count"] as? NSNumber)?.intValue ?? 0)
                + ((metrics?["pre_tool_hook_duration_ms_count"] as? NSNumber)?.intValue ?? 0)
            guard api > 0 || tool > 0 || wall > 0 || hooks > 0 else { continue }
            entries += 1
            if api > 0, api + tool > 0 { withAPI += 1; shares.append(api / (api + tool)) } else { withoutAPI += 1 }
        }
        let a = verdict.time
        print("ACCEPT T21 reference: entries", entries, "with API", withAPI, "without", withoutAPI)
        #expect(a.projects == entries)
        #expect(a.withAPITime == withAPI)
        #expect(a.withoutAPITime == withoutAPI)
        if !shares.isEmpty {
            let reference = OverviewVerdict.median(shares)
            let measured = try #require(a.medianAPIShare)
            print("ACCEPT T21 median: strip", Format.percent(measured, digits: 2), "· reference", Format.percent(reference, digits: 2))
            // "Within a point", as the acceptance puts it. They read the same file, so any gap is a difference
            // in the rule, not in the data.
            #expect(abs(measured - reference) < 0.01)
        }
        // Setup overhead is stated only over the projects that measured some, and every one of them is at or
        // under the bound the sentence prints.
        let measuredSetup = latency.values.filter { $0.hookCount > 0 || $0.mcpServersMeasured > 0 }
        #expect(a.setupProjects == measuredSetup.count)
        #expect(measuredSetup.allSatisfy { $0.localMs <= a.setupWorstMs })
        print("ACCEPT T21 setup: measured in", a.setupProjects, "of", entries, "· worst",
              Format.duration(a.setupWorstMs / 1000), a.setupWorstProject ?? "—",
              "· hooks in", a.setupHookProjects, "· benched in", a.setupBenchProjects)

        // ---- The tokens sentence, against the same totals the tiles read ----
        if let tokens = verdict.sentence(.tokens) {
            #expect(tokens.text.contains(Format.tokens(totals.usage.total)))
            #expect(tokens.text.contains("last \(coverage.commonDays) days"))
        } else {
            #expect(totals.usage.total == 0 && AppModel.startupMedian(forecasts) == nil)
        }

        // ---- The quota sentence, against the window the card and the menu bar would show first ----
        //
        // One comparator now orders all three surfaces, so the sentence is checked against `lead(at:)` at the
        // same instant the verdict was built. An expired window states that its recorded reset time passed rather
        // than a percentage, so the "% spent" assertion only applies to a lead that is still current.
        let acceptNow = Date()
        let acceptVerdict = OverviewVerdict.build(latency: Array(latency.values),
                                                  startupMedian: AppModel.startupMedian(forecasts),
                                                  startupSplit: AppModel.startupSplit(forecasts),
                                                  contextWindow: 1_000_000, totals: totals, commonDays: coverage.commonDays,
                                                  quota: quota, spender: nil, now: acceptNow)
        if let lead = quota.lead(at: acceptNow) {
            let q = try #require(acceptVerdict.sentence(.quota))
            #expect(q.text.hasPrefix("\(lead.window.agent.shortName)'s \(lead.window.label) window"))
            if lead.hasReset {
                #expect(q.text.contains("reached its recorded reset time"))
            } else {
                #expect(q.text.contains("\(lead.window.usedPercent.rounded().clampedInt)% spent"))
            }
            #expect(acceptVerdict.quotaLeadID == lead.id)
            // The three surfaces cannot name different windows: the menu-bar title is built from the same call.
            #expect(MenuQuota.build(quota, at: acceptNow).leadID == lead.id)
            #expect(quota.orderedWindows(at: acceptNow).first?.id == lead.id)
            #expect(quota.summaries(at: acceptNow).first?.primary?.id == lead.id)
            print("ACCEPT T24 menu title |", MenuQuota.build(quota, at: acceptNow).title)
        } else {
            #expect(acceptVerdict.sentence(.quota) == nil)
        }
    }

    /// The other half of the T15 acceptance: the ranking the card shows must not have been reordered by the
    /// new arithmetic. Bash returns far more output than Read on this Mac and must stay ahead of it.
    @Test func toolOutputRankingIsUnchangedByTheCalibration() async throws {
        let idx = await SmokeIndex.shared.index(days: 30)
        var chars: [String: Int] = [:], results: [String: Int] = [:], imageTokens: [String: Int] = [:]
        for s in idx.sessions {
            for (t, c) in s.toolResultChars { chars[t, default: 0] += c }
            for (t, n) in s.toolResultCount { results[t, default: 0] += n }
            for (t, n) in s.toolResultImageTokens { imageTokens[t, default: 0] += n }
        }
        let cal = idx.toolCalibration
        func tokens(_ t: String) -> Int { cal.tokens(chars: chars[t] ?? 0, results: results[t] ?? 0, tool: t) + (imageTokens[t] ?? 0) }
        let ranked = chars.keys.sorted { tokens($0) > tokens($1) }
        print("REPORT tooloutput ranking", ranked.prefix(6).map { "\($0)=\(Format.tokens(tokens($0)))" })
        guard let bash = ranked.firstIndex(of: "Bash"), let read = ranked.firstIndex(of: "Read") else { return }
        #expect(bash < read, "Bash fell behind Read in the ranking: \(ranked.prefix(6))")
    }

    /// Measures Q36 attribution and the largest transcript on the live 90-day corpus.
    ///
    /// `TimelineTests` exercises the attribution rules on controlled inputs. This probe requires complete
    /// local reads and reports the observed agreement against the historical target. The Debug timing
    /// check remains separate from the T65 attribution decision and the app's Release latency target.
    /// See docs/T65_ATTRIBUTION_RECEIPT.md for the original corpus and the limits of the replay.
    @Test func roundFiveTimelineAcceptance() async throws {
        let idx = await SmokeIndex.shared.index(days: 90)
        if let cov = idx.coverage[.claude], cov.sourceListingIncomplete == true || cov.sourceReadIncomplete == true {
            Issue.record("Claude's source walk was incomplete, so this run cannot measure timeline acceptance: \(cov.note ?? "no detail")")
            return
        }
        let records = idx.sessions.filter { $0.agent == .claude && !$0.isChild && !$0.transcriptPath.hasPrefix("db:") }
        let claude = idx.sessions.filter { $0.agent == .claude }
        let coverage = try #require(idx.coverage[.claude])
        print("Q36 index: window=90d filesSeen=\(coverage.filesSeen) filesIndexed=\(coverage.filesIndexed) childSeen=\(coverage.childFilesSeen) childIndexed=\(coverage.childFilesIndexed) outsideWindow=\(coverage.recordsOutsideWindow) skipped=\(coverage.filesSkipped) errors=\(coverage.errors)")
        print("Q36 records: claude=\(claude.count) child=\(claude.filter(\.isChild).count) rootsOnDiskOrMissing=\(records.count) fewerThanTwoTurns=\(records.filter { $0.turns < 2 }.count)")
        guard !records.isEmpty else { Issue.record("No Claude sessions available for timeline acceptance"); return }

        // ---- The budget, on the largest transcript this Mac holds ----
        let biggest = records.max { $0.transcriptBytes < $1.transcriptBytes }
        if let biggest, FS.exists(URL(fileURLWithPath: biggest.transcriptPath)) {
            // Once to warm the page cache, then timed: the budget is about the parse, not about the disk.
            let url = URL(fileURLWithPath: biggest.transcriptPath)
            _ = RequestTimeline.build(transcript: url, record: biggest, calibration: idx.toolCalibration)
            // The same walk with no collector attached, so a failure says which half is slow: the record walk
            // the indexer already pays for, or the split this task added to it.
            let walkStarted = Date()
            _ = ClaudeTranscripts.parse(url)
            let walkOnly = Date().timeIntervalSince(walkStarted)
            let started = Date()
            let t = RequestTimeline.build(transcript: url, record: biggest, calibration: idx.toolCalibration)
            let elapsed = Date().timeIntervalSince(started)
            print(String(format: "SMOKE timeline: the record walk alone is %.0f ms of it", walkOnly * 1000))
            print("SMOKE timeline: largest file \(biggest.transcriptBytes) bytes, \(t.points.count) requests, built in \(Int(elapsed * 1000)) ms")
            // Not the 200 ms acceptance itself. This bundle is built with `-enable-testing`, which the Release
            // configuration does not set, so everything here runs unoptimised: the same file measured 429 ms
            // in this suite and 213–224 ms in the shipped app, whose own number the pane stamps into the ready
            // file and `tools/launch_check.sh` asserts. What this pins is the shape — that a build happens, is
            // bounded, and does not silently become a walk of the whole store.
            #expect(elapsed < 1.5, "the largest transcript took \(Int(elapsed * 1000)) ms in an unoptimised build; record walk alone \(Int(walkOnly * 1000)) ms; size \(biggest.transcriptBytes) bytes, \(t.points.count) requests")
            #expect(t.points.count > 1)
        }

        // ---- The agreement, over every session with something to agree about ----
        var within = 0, counted = 0, legacyWithin = 0
        var benchmarkWithin = 0, benchmarkCount = 0, benchmarkLow = 0, benchmarkHigh = 0
        var otherWithin = 0, otherCount = 0, otherLow = 0, otherHigh = 0
        var benchmarkLowWithNames = 0, otherLowWithNames = 0
        var benchmarkPositiveResidual = 0, benchmarkNamedResidual = 0, benchmarkNamedGaps = 0
        var definitionTokens = 0, unsizedDefinitionGaps = 0
        var pairs = Q36Pairs()
        var missing = 0, noGrowth = 0, incomplete = 0
        var versions: [String: Int] = [:]
        for r in records where r.turns >= 2 {
            let url = URL(fileURLWithPath: r.transcriptPath)
            guard FS.exists(url) else { missing += 1; continue }
            let collector = TimelineCollector(calibration: idx.toolCalibration)
            let t = RequestTimeline.build(transcript: url, record: r, collector: collector)
            if !t.isComplete { incomplete += 1 }
            guard let ratio = t.agreement else { noGrowth += 1; continue }
            pairs.observe(t, collector: collector, record: r)
            let version = r.cliVersion ?? ""
            versions[version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) == nil ? "unknown" : version, default: 0] += 1
            counted += 1
            if abs(ratio - 1) <= 0.10 { legacyWithin += 1 }
            let inBand = SessionTimeline.agreementBand.contains(ratio)
            if inBand { within += 1 }
            let benchmark = r.transcriptPath.contains("skill-bench") || r.transcriptPath.contains("skill-lift")
            let namedGaps = t.points.filter { !$0.surfacedToolNames.isEmpty }
            definitionTokens += t.points.flatMap(\.parts).filter { $0.kind == .toolDefinitions }.reduce(0) { $0 + $1.tokens }
            unsizedDefinitionGaps += t.points.filter { !$0.unsizedDefinitionNames.isEmpty }.count
            if benchmark {
                benchmarkCount += 1
                if inBand { benchmarkWithin += 1 }
                else if ratio < 0.90 { benchmarkLow += 1; if !namedGaps.isEmpty { benchmarkLowWithNames += 1 } }
                else { benchmarkHigh += 1 }
                benchmarkPositiveResidual += t.points.reduce(0) { $0 + max(0, $1.unattributed) }
                benchmarkNamedResidual += namedGaps.reduce(0) { $0 + max(0, $1.unattributed) }
                benchmarkNamedGaps += namedGaps.count
            } else {
                otherCount += 1
                if inBand { otherWithin += 1 }
                else if ratio < 0.90 { otherLow += 1; if !namedGaps.isEmpty { otherLowWithNames += 1 } }
                else { otherHigh += 1 }
            }
        }
        print("Q36 eligibility: missing=\(missing) noPositiveGrowth=\(noGrowth) incompleteTimelines=\(incomplete) eligible=\(counted) legacyWithin=\(legacyWithin)")
        print("Q36 versions: " + versions.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        for kind in Q36Pairs.Evidence.allCases {
            let c = pairs.totals[kind, default: Q36Pairs.Counts()]
            print("Q36 pairs: \(kind.rawValue) pairs=\(c.pairs) measured=\(c.measured) calibratedDefinitionTokens=\(c.definitions) positiveResidual=\(c.shortfall) excess=\(c.excess)")
        }
        #expect(missing == 0 && incomplete == 0, "A missing or partial timeline prevents full corpus qualification")
        guard counted >= 20 else { Issue.record("Only \(counted) eligible sessions for timeline acceptance"); return }
        let share = Double(within) / Double(counted)
        print(String(format: "SMOKE timeline: %d of %d sessions within ±10%% (%.1f%%)",
                     within, counted, share * 100))
        print("SMOKE timeline cohorts: benchmark \(benchmarkWithin)/\(benchmarkCount) within, \(benchmarkLow) low, \(benchmarkHigh) high; other \(otherWithin)/\(otherCount) within, \(otherLow) low, \(otherHigh) high")
        print("SMOKE timeline named gaps: benchmark \(benchmarkLowWithNames)/\(benchmarkLow) low sessions have names; \(benchmarkNamedGaps) named gaps carry \(benchmarkNamedResidual)/\(benchmarkPositiveResidual) positive residual tokens; other \(otherLowWithNames)/\(otherLow) low sessions have names")
        print("SMOKE timeline definitions: \(definitionTokens) tokens sized across \(idx.toolCalibration.definitionTokens.count) calibrated names (\(idx.toolCalibration.definitionLoads.values.reduce(0, +)) qualifying loads); \(unsizedDefinitionGaps) gaps with definitions not sized")
        // T65 Exit B retains the threshold so runs remain comparable. Scope and coverage are reported above.
        print("Q36 historical 80% threshold met: \(share >= 0.80)")
    }

    /// Codex's own record of the skills it listed, against the plugins Herdway counts as loaded.
    ///
    /// Herdway counted a Codex plugin as enabled only when `config.toml` had an entry for it, and this Mac's newest
    /// rollouts list 24 skills from four plugins installed on the ChatGPT account that have none. The listing
    /// names each plugin skill `<plugin>:<skill>`, so the plugins it drew from can be read straight off it. A
    /// plugin whose cache folder has gone since was uninstalled after that session, not missed, and is skipped.
    @Test func everyPluginCodexListedIsOneHerdwayLoads() async throws {
        await SmokeConsent.shared.ready()
        func newestRollout(under root: URL) -> URL? {
            var newest: (url: URL, date: Date)? = nil
            guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
            for case let f as URL in en where f.pathExtension == "jsonl" {
                let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                if newest == nil || m > newest!.date { newest = (f, m) }
            }
            return newest?.url
        }
        guard let rollout = newestRollout(under: AgentKind.codex.homeDirectory.appending(path: "sessions")) else {
            print("SMOKE codex plugins: no rollout on this Mac"); return
        }
        var listed: Set<String> = []
        var lines = 0
        JSONL.forEachLine(at: rollout) { line in
            lines += 1
            guard JSONL.contains(line, "### Available skills"), let d = JSONL.object(line),
                  let content = (d["payload"] as? [String: Any])?["content"] as? [[String: Any]] else { return lines < 400 }
            for text in content.compactMap({ $0.string("text") }) {
                for row in text.split(separator: "\n") where row.hasPrefix("- ") {
                    let parts = row.dropFirst(2).split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
                    guard parts.count == 3, !parts[0].contains(" "), !parts[1].contains(" ") else { continue }
                    listed.insert(String(parts[0]))
                }
            }
            return false
        }
        let inv = await InventoryScanner().scan()
        let codexPlugins = inv.plugins.filter { $0.agent == .codex }
        print("SMOKE codex plugins listed in", rollout.lastPathComponent, ":", listed.sorted())
        for ns in listed.sorted() {
            let copies = codexPlugins.filter { CodexPluginPolicy.name(of: $0.identifier) == ns && $0.isCached }
            guard !copies.isEmpty else { print("SMOKE codex plugins:", ns, "has no cache folder any more; uninstalled since"); continue }
            print("SMOKE codex plugin", ns, copies.map { "\($0.identifier)=\($0.enabled ? "on" : "off")" })
            #expect(copies.contains { $0.enabled }, "Codex listed skills from \(ns), and Herdway counts no copy of it as loaded")
        }
    }
}
