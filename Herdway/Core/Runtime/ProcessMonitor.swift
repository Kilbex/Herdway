import Foundation

/// Samples running agent processes (and their MCP/hook children), and joins them to the agents' own
/// live-session files so each session shows its context size and cost.
actor ProcessMonitor {
    /// Which processes to sample. `PSQuery` and `PSRow` are also used by the `ps` fallback and test fixtures.
    ///
    /// The whole machine is 2,791 rows and 460 KB of command text on this Mac, and the fork costs 0.12 s of
    /// CPU. Asking for it thirty times a minute is six per cent of a core before Herdway parses a byte of it.
    /// The agent trees are sixteen rows, and asking for those by pid costs 0.01 s.
    enum PSQuery: Sendable, Equatable {
        case all
        case pids([Int32])
    }

    /// How often the whole machine is listed. Between those, only the processes already known to belong to an
    /// agent tree are re-read — which is what the Live Runtime table shows and what has to stay live. The cost
    /// is that a newly launched agent, or a server an agent spawns, appears on the next full pass rather than
    /// within two seconds; the header says when that pass was.
    static let fullListInterval: TimeInterval = 10

    /// While headless (main window and menu popover both closed), poll active agent trees at 5 s instead of
    /// 2 s: 20-second permission-wait notices and 20-second Work Notes quiet periods stay inside budget while
    /// cutting background wakeups by 60%.
    static let headlessActiveInterval: TimeInterval = 5

    /// With no agent tree to re-read, a light pass only revisits session files. One full pass per discovery
    /// interval still finds a newly started agent within the same ten-second bound as before.
    static func periodicInterval(preferred: TimeInterval, hasAgentProcesses: Bool, uiVisible: Bool = true) -> TimeInterval {
        let base = preferred.isFinite ? max(1, preferred) : 2
        guard hasAgentProcesses else { return max(base, fullListInterval) }
        return uiVisible ? base : max(base, headlessActiveInterval)
    }

    private let rowsProvider: @Sendable (PSQuery) -> [PSRow]
    private let clock: @Sendable () -> Date
    private let antigravityRoots: [URL]
    private var antigravityLive = AntigravityLiveReader()
    private var checkoutRoots: [String: String] = [:]
    private let claudeHome: URL?
    private let codexHome: URL?
    /// Which of the given pids holds each of these Codex threads' writer locks open. Injected by tests, whose pids
    /// are fixtures; the real one asks the kernel for each process's open files (`writerLockHolders(ids:among:)`).
    private let lockHolders: @Sendable (Set<String>, [Int32]) -> [String: Int32]

    /// Verdicts for command lines already judged, so an unchanged process costs a dictionary lookup.
    private var classifier = MCPClassifier()
    private var lastFullSample: Date?
    /// Carried across light passes: the orphan list is a fact about the whole machine, and re-deriving it is
    /// the expensive half of a sample. Blanking it between full passes would make the Runtime section's
    /// warning box and the Doctor's finding blink in and out every two seconds.
    private var lastOrphans: [LiveProcess] = []
    /// The pids of the last full pass's agent trees — what a light pass asks about.
    private var lastTreePids: [Int32] = []
    /// Transcript readings keyed by path, with the file stamp they were taken at. A live session's
    /// context cannot change without its transcript changing, so an unchanged file is not re-read: this is a
    /// 512 KB tail read plus a JSON parse per live session, and it ran every two seconds whether or not the
    /// agent had written a byte. An idle session is the common case — the window is open, the model is not
    /// running — and it is exactly the case that paid the most.
    ///
    /// An empty reading is cached as deliberately as a full one: a transcript whose tail carries no assistant
    /// turn yet has been read, and re-reading the same bytes cannot make one appear.
    private var claudeTail: [String: (stamp: LiveTranscriptStamp, series: [ContextSample], model: String?, wholeFile: Bool, end: ConversationEnd,
                                      recap: LiveRecap?)] = [:]
    private var codexTail: [String: (stamp: LiveTranscriptStamp, series: [CodexSessions.ContextReading], wholeFile: Bool)] = [:]
    /// The cursor holds the stamp of the open file, so an unchanged rollout need not be reopened.
    private var codexTurns: [String: CodexTurnCursor] = [:]

    /// One request's context, with the id the agent stamped on it.
    ///
    /// The id is what makes an append idempotent. Two consecutive samples read overlapping windows of the
    /// same growing file, so the run they share has to be recognised rather than appended a second time, and
    /// for Claude the request id says so exactly.
    struct ContextSample: Sendable, Equatable {
        var key: String
        var tokens: Int
    }

    /// How many requests of one live session the series keeps. A session runs for hours and a card is 300 pt
    /// wide; this is a bound on the memory a long-running window can accumulate, not a display limit.
    static let liveSeriesLimit = 240

    /// What each live transcript has shown so far, keyed by its path.
    ///
    /// One tail is not a shape: a 64 KB Claude tail yields a median of 6 requests on this Mac (p10 1, p90 10,
    /// over 345 transcripts) and a 256 KB Codex tail a median of 9 readings (p10 3, p90 21, over the 300
    /// newest rollouts). So the series is seeded from the first tail that answers and appended to on every
    /// later read, and it grows past what one window holds for as long as the window is open. Pruned with the
    /// tail caches, so a session that is no longer live takes its series with it.
    private struct LiveSeries<E> {
        var samples: [E] = []
        /// True when the series omits the beginning of the session, either because the first read was a tail
        /// or because the oldest readings have fallen past the retention limit.
        var fromTail = true
    }
    private var claudeSeries: [String: LiveSeries<ContextSample>] = [:]
    private var codexSeries: [String: LiveSeries<Int>] = [:]
    /// Last readable session file for each live Claude process. A partially written JSON file must not
    /// discard the chart accumulated before it; only its current card waits for a successful read.
    private var claudePathsByPID: [Int32: String] = [:]
    /// Codex's thread-name index, parsed once per change of the file rather than once per sample.
    ///
    /// `~/.codex/session_index.jsonl` is 130 KB on this Mac and every line of it was JSON-decoded to build a
    /// name lookup for at most a handful of live threads — thirty times a minute, whether or not Codex had
    /// written anything. Keyed on the file's modification time, so a new thread's name still appears within
    /// one sample of Codex writing it.
    private var codexNames: (mtime: Date, names: [String: String])?

    init(rows: (@Sendable (PSQuery) -> [PSRow])? = nil,
         now: @escaping @Sendable () -> Date = { Date() }, claudeHome: URL? = nil, codexHome: URL? = nil, antigravityRoots: [URL]? = nil,
         lockHolders: @escaping @Sendable (Set<String>, [Int32]) -> [String: Int32] = { ProcessMonitor.writerLockHolders(ids: $0, among: $1) }) {
        let native = NativeProcessSampler()
        self.rowsProvider = rows ?? { native.rows(query: $0) }
        self.clock = now
        self.antigravityRoots = antigravityRoots ?? (rows == nil ? AgentKind.antigravity.dataDirectories : [])
        self.claudeHome = claudeHome
        self.codexHome = codexHome
        self.lockHolders = lockHolders
    }

    /// Exposed for the cache-lifetime regression test; these entries must disappear after the last writer exits.
    var retainedCodexCacheEntryCount: Int { codexTail.count + codexSeries.count + codexTurns.count + codexFound.count + (codexNames == nil ? 0 : 1) }

    /// `force` takes the whole machine whatever the clock says: the scan's runtime phase and the re-sample
    /// after a Quit both need a list that is true now, not one up to ten seconds old.
    func sample(inventory inv: Inventory, sessions: SessionIndex, force: Bool = false) async -> RuntimeSnapshot {
        var snap = RuntimeSnapshot()
        let now = clock()
        let full = Self.wantsFullList(force: force, lastFull: lastFullSample, now: now)
        let query: PSQuery = full ? .all : .pids(lastTreePids)
        // Off the actor's own executor. `Shell.runSync` drains two pipes and polls `isRunning` in 20 ms
        // sleeps, so calling it here parked a cooperative-pool thread for the whole of every `ps`.
        let provider = rowsProvider
        let rows = await Task.detached(priority: .userInitiated) { provider(query) }.value
        var procs: [Int32: LiveProcess] = [:]
        for r in rows {
            procs[r.pid] = LiveProcess(pid: r.pid, ppid: r.ppid, cpuPercent: r.cpu, rssBytes: r.rss * 1024, elapsedSeconds: r.elapsed, command: r.args, executable: r.executable,
                                       agent: nil, role: .unknown, matchedMCPServer: nil, children: [], depth: 0, arguments: r.argv)
        }
        // Children map (ignore self-parented processes to prevent cycles).
        var children: [Int32: [Int32]] = [:]
        for p in procs.values where p.ppid != p.pid { children[p.ppid, default: []].append(p.pid) }

        // Identify agent roots.
        //
        // This runs for every process on the machine, so the order matters: the basename is an ASCII scan of
        // the executable (argv[0], or a `ps` line's first word) rather than a Foundation `URL` (13 ms per sample
        // over 2,791 rows, against 0.3 ms),
        // and the four `contains` calls that look for a Codex app bundle — 17 ms per sample, on every row,
        // whatever it was — now sit behind one byte scan for "codex".
        func agentFor(_ p: LiveProcess) -> AgentKind? { Self.agent(executable: p.executable, command: p.command, arguments: p.arguments) }
        var roots: [Int32] = []
        for (pid, var p) in procs {
            if let a = agentFor(p) {
                p.agent = a; p.role = .agent; procs[pid] = p; roots.append(pid)
            }
        }
        // Descendants of roots. The enabled-server list is built once rather than per child: it was rebuilt
        // inside the loop, copying every `MCPServerRecord` each time.
        let enabled = inv.mcpServers.filter(\.enabled)
        var visited: Set<Int32> = []
        func walk(_ pid: Int32, agent: AgentKind, depth: Int) {
            guard depth <= 64 else { return }
            for c in children[pid] ?? [] {
                guard visited.insert(c).inserted, var p = procs[c] else { continue }
                if p.role == .agent {
                    // Where it was found. A nested agent kept depth 0, so it sorted among the top-level roots with
                    // no indent while its own children were indented from the depth it was walked at: an agent that
                    // relaunched itself read as a second session beside its parent rather than as the process under it.
                    p.depth = depth; procs[c] = p
                    walk(c, agent: p.agent ?? agent, depth: depth + 1); continue
                }
                p.agent = agent; p.depth = depth
                let base = Self.baseName(p.executable)
                let parent = procs[pid]
                // Three passes: a server's own script or package argument first, then the exact command line the
                // agent launched it with, and only then the bare command. Every `node …` server resolves to the same
                // interpreter, so matching on that alone labelled each `node` child as whichever server came first
                // in the config.
                if let m = Self.bestDistinctiveMatch(enabled, command: p.command, agent: agent)
                    ?? enabled.first(where: { Self.launchedAs($0, command: p.command, arguments: p.arguments) })
                    ?? enabled.first(where: { s in s.args.allSatisfy { !$0.contains("/") } && s.resolvedCommand.map { p.command == $0 || p.command.hasPrefix($0 + " ") } == true }) {
                    p.role = .mcpServer; p.matchedMCPServer = m.name
                } else if let parent, parent.role == .mcpServer, let name = parent.matchedMCPServer, Self.isLauncher(parent) {
                    // What a matched launcher started is that server: `npx -y @scope/server` runs as `npm exec …`
                    // (matched by its package) and the server itself as `node ~/.npm/_npx/<hash>/node_modules/.bin/…`,
                    // a path that names neither the package nor the configured command. Only through a launcher:
                    // whatever a server's own process starts (a browser, `git`) is not the server.
                    p.role = .mcpServer; p.matchedMCPServer = name
                } else if base.lowercased().contains("mcp") || (["npx", "uvx", "node", "python", "python3", "bun", "deno"].contains(base) && Self.argumentsAfterProgram(p.command, p.arguments).contains { $0.lowercased().contains("mcp") && !$0.hasPrefix("-") }) {
                    p.role = .mcpServer
                } else if Self.helperBases.contains(base) || p.command.contains("--type=") {
                    p.role = .helper
                } else {
                    p.role = .subprocess
                }
                procs[c] = p
                walk(c, agent: agent, depth: depth + 1)
            }
        }
        // Only the roots with no agent above them. `walk` already descends into a nested agent, one level deeper; walking it again as a root
        // (in the order a dictionary happened to give) rewrote its children's depth to 1, so a row's indent and place in the list changed
        // between two samples of an unchanged tree.
        let rootSet = Set(roots)
        func hasAgentAbove(_ pid: Int32) -> Bool {
            var current = procs[pid]?.ppid
            for _ in 0..<64 {
                guard let c = current, c != pid, let p = procs[c] else { return false }
                if rootSet.contains(c) { return true }
                current = p.ppid
            }
            return false
        }
        for r in roots.sorted() where !hasAgentAbove(r) {
            visited.insert(r)
            walk(r, agent: procs[r]!.agent!, depth: 1)
        }
        for (pid, var p) in procs where p.agent != nil { p.children = children[pid] ?? []; procs[pid] = p }
        snap.processes = Self.treeOrder(procs.values.filter { $0.agent != nil })
        // Orphan detection asks about the whole machine, and its answer changes when an agent exits — not on
        // a two-second cadence. A light pass carries the last full pass's answer forward, with the time it
        // was taken, rather than reporting an empty list it never looked for.
        if full {
            snap.orphans = Self.orphans(in: procs.values, servers: inv.mcpServers,
                                        selfPid: ProcessInfo.processInfo.processIdentifier, classifier: &classifier)
            classifier.prune(alive: Set(procs.keys))
            lastOrphans = snap.orphans
            lastFullSample = now
            lastTreePids = snap.processes.map(\.pid)
            snap.orphansSampledAt = now
        } else {
            snap.orphans = lastOrphans
            snap.orphansSampledAt = lastFullSample
        }

        // ---- Live sessions ----
        // Claude's session file names its own process. Keep only Claude roots here: mapping every process on
        // the Mac into a second dictionary cost memory on each full pass and could accept a recycled pid now
        // owned by a different program as a live Claude session.
        var claudeElapsed: [Int32: TimeInterval] = [:]
        for p in snap.processes where p.agent == .claude && p.role == .agent { claudeElapsed[p.pid] = p.elapsedSeconds }
        snap.liveSessions = claudeSessions(alive: claudeElapsed, now: now, sessions: sessions) + codexSessions(procs: snap.processes, sessions: sessions, now: now)
        let antigravity = antigravityLive.sessions(roots: antigravityRoots, processes: snap.processes, index: sessions)
        snap.liveSessions += antigravity
        var linkedPIDs = Set(antigravity.compactMap(\.pid))
        for pid in Array(linkedPIDs) {
            var child = pid
            for _ in 0..<12 {
                guard let parent = procs[child]?.ppid, parent != child, let info = procs[parent] else { break }
                if Self.baseName(info.executable) == "agy" { linkedPIDs.insert(parent); break }
                if !Self.baseName(info.executable).hasPrefix("language_server") { break }
                child = parent
            }
        }
        for a in [AgentKind.antigravity, .opencode, .copilot, .cursor] {
            // One card per process a person started, not per process. An agent of the same kind below another is
            // part of it; an agent of another kind above (an `agy` run from Claude Code's shell) is its own session.
            // Antigravity's app and IDE run their agents in a language server that lives as long as the window, busy or
            // not, so it is listed with its servers but gets no session card — as Cursor's app gets none. `agy` does,
            // including one the app's agent runs as a command: the language server above it has no card to be part of.
            let windowServer: (LiveProcess) -> Bool = { a == .antigravity && Self.baseName($0.executable).hasPrefix("language_server") }
            for p in snap.processes where p.agent == a && p.role == .agent && !Self.hasAgentAbove(p, ofKind: a, in: procs, ignoring: windowServer)
                && !windowServer(p) && !linkedPIDs.contains(p.pid) {
                snap.liveSessions.append(LiveSession(agent: a, sessionId: "pid-\(p.pid)", pid: p.pid, name: "\(a.displayName) (pid \(p.pid))", cwd: "", status: "running", startedAt: now.addingTimeInterval(-p.elapsedSeconds), version: nil, transcriptPath: nil, contextTokens: nil, contextWindow: a.defaultContextWindow, usage: nil, costEstimate: nil, lastActivity: nil, model: nil, isProcessAlive: true))
            }
        }
        let folders = Set(snap.liveSessions.map(\.cwd).filter { $0.hasPrefix("/") })
        checkoutRoots = checkoutRoots.filter { folders.contains($0.key) }
        for folder in folders where full || checkoutRoots[folder] == nil {
            checkoutRoots[folder] = PromptRule.gitRoot(from: folder).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } ?? ""
        }
        for i in snap.liveSessions.indices {
            let item = snap.liveSessions[i]
            snap.liveSessions[i].checkoutPath = checkoutRoots[item.cwd]?.nonEmpty
            if item.parentSessionId == nil {
                snap.liveSessions[i].parentSessionId = sessions.record(id: item.agent.rawValue + "|" + item.sessionId)?.parentSessionId
            }
        }
        snap.sampledAt = now
        return snap
    }

    /// `alive` maps each sampled pid to how long its process has been running.
    private func claudeSessions(alive processes: [Int32: TimeInterval], now: Date, sessions: SessionIndex) -> [LiveSession] {
        guard !processes.isEmpty else {
            claudeTail.removeAll()
            claudeSeries.removeAll()
            claudePathsByPID.removeAll()
            return []
        }
        let dir = (claudeHome ?? AgentKind.claude.homeDirectory).appending(path: "sessions")
        var out: [LiveSession] = []
        var seen: Set<String> = []
        defer {
            claudePathsByPID = claudePathsByPID.filter { processes[$0.key] != nil }
            let retained = seen.union(claudePathsByPID.values)
            claudeTail = claudeTail.filter { retained.contains($0.key) }
            claudeSeries = claudeSeries.filter { retained.contains($0.key) }
        }
        for f in FS.children(of: dir) where f.pathExtension == "json" {
            // `Int32(pid)` traps on a value outside its range, and the pid comes out of a file Herdway does
            // not write; a number that is no pid identifies no process either way.
            guard let d = JSONC.object(at: f), let pid = d.int("pid").flatMap({ Int32(exactly: $0) }), let sid = d.string("sessionId"),
                  !sid.isEmpty, sid != ".", sid != "..", !sid.contains("/"), !sid.contains("\\"), !sid.contains("\0") else { continue }
            guard let elapsed = processes[pid] else { continue }
            // A session file outlives a Claude Code that crashed, and macOS hands its pid to the next process that
            // asks. That process started after the session did; the one that wrote the file started first (about
            // two seconds first, here). Taken on the pid alone, a stale file came back as a live session on every
            // whole-machine pass and vanished between them.
            if let started = d.double("startedAt"), !Self.couldHaveWritten(sessionStartedAt: Date(timeIntervalSince1970: started / 1000),
                                                                             processElapsed: elapsed, now: now) {
                claudePathsByPID[pid] = nil
                continue
            }
            let alive = true
            let cwd = d.string("cwd") ?? ""
            let transcript = (claudeHome ?? AgentKind.claude.homeDirectory).appending(path: "projects/\(ClaudeConfig.projectDirectoryName(for: cwd))/\(sid).jsonl")
            claudePathsByPID[pid] = transcript.path
            var ctx: Int? = nil, model: String? = nil, usage: TokenUsage? = nil, cost: Double? = nil, window = 200_000
            let record = sessions.record(id: "claude|\(sid)")
            if let rec = record { usage = rec.usage; cost = rec.costEstimate; model = rec.primaryModel; window = rec.contextWindow ?? window }
            let stamp = LiveTranscriptStamp(transcript)
            seen.insert(transcript.path)
            let read = tailOfClaudeTranscript(transcript, stamp: stamp)
            ctx = read.series.last?.tokens
            model = read.model ?? model
            // Seeded on the first sample that sees this transcript, appended to on every later one. An
            // unchanged file returns the cached tail, whose entries the series already holds, so an idle
            // session's append is a comparison and nothing else.
            let series = Self.updating(claudeSeries[transcript.path] ?? LiveSeries(), with: read.series,
                                       wholeFile: read.wholeFile, id: { $0.key })
            claudeSeries[transcript.path] = series
            // Recomputed from the cached reading rather than cached itself: the rule mixes the tail's own two
            // values with the indexed record's model, and that record is replaced by every scan.
            if let c = ctx {
                let settingsModel = claudeHome == nil ? ClaudeTranscripts.currentSettingsModel() : ""
                if c > 200_000 || (model ?? "").contains("[1m]") || (settingsModel.contains("[1m]") && settingsModel.hasPrefix(model ?? "~")) { window = 1_000_000 }
            }
            // As the index reads it: a natively 1M model's window is 1M before the session has grown past 200K.
            window = ClaudeModelBudget.window(model: model, fallback: window)
            // Working, waiting for the person or ready, as Claude Code wrote it beside the pid (T81) — and, for a
            // ready session, whether the transcript ends with the person stopping the turn.
            var turn = LiveTurn.claude(status: d.string("status"), waitingFor: d.string("waitingFor"),
                                       statusUpdatedAtMs: d.double("statusUpdatedAt"), now: now)
            if turn?.phase == .ready {
                turn?.interrupted = read.end.interrupted
                turn?.problem = read.end.problem
                turn?.finished = read.end.finished
            }
            out.append(LiveSession(agent: .claude, sessionId: sid, pid: pid, name: d.string("name") ?? sid, cwd: cwd,
                                   projectAssociation: record?.projectAssociation, status: d.string("status") ?? "running",
                                   startedAt: (d.double("startedAt")).map { Date(timeIntervalSince1970: $0 / 1000) }, version: d.string("version"), transcriptPath: transcript.path,
                                   contextTokens: ctx, contextWindow: window, usage: usage, costEstimate: cost, lastActivity: stamp?.modified, model: model, isProcessAlive: alive,
                                   contextSeries: series.samples.map(\.tokens), contextSeriesFromTail: series.fromTail, turn: turn, recap: read.recap))
        }
        return out
    }

    /// Whether a process that has been running for `processElapsed` could have written a session file that says
    /// it started at `sessionStartedAt`. `ps` reports elapsed time in whole seconds, hence the slack.
    static func couldHaveWritten(sessionStartedAt: Date, processElapsed: TimeInterval, now: Date) -> Bool {
        now.addingTimeInterval(-processElapsed) <= sessionStartedAt.addingTimeInterval(5)
    }

    /// The context of each request in a live Claude transcript's tail, re-read only when the file has moved.
    ///
    /// A transcript with no modification time is read every time: that is a file `stat` could not answer for,
    /// and caching a reading against "unknown" would pin whatever was there when it first failed.
    ///
    /// `wholeFile` says the window reached byte 0, which is the only way to know the series starts where the
    /// session did rather than where the tail did — the difference the card's caption states.
    ///
    /// `recap` is Claude Code's recap of the pause the session is in (T96), read from the same bytes: the newest
    /// `away_summary` no prompt follows (`RecapReader.newest(in:)`). Of the 89 transcripts on this Mac whose newest
    /// recap is newer than their last prompt, 87 hold it inside the last 64 KB; the other two hold it 0.65 and 2.1 MB
    /// back, after 72 and 283 assistant records a background task's notification set going. The live line says
    /// nothing for those rather than read further on every sample; the inspector, which reads the whole file once, has
    /// them. Finding it costs a median 0.08 ms over a 64 KB tail (p90 0.21 ms, worst 0.7 ms, Release, the 379 top-level
    /// transcripts here), and only on a sample where the file moved. The recap is held here with the reading, in memory,
    /// and nowhere else.
    private func tailOfClaudeTranscript(_ url: URL, stamp: LiveTranscriptStamp?) -> (series: [ContextSample], model: String?, wholeFile: Bool, end: ConversationEnd,
                                                                    recap: LiveRecap?) {
        if let stamp, let hit = claudeTail[url.path], hit.stamp == stamp { return (hit.series, hit.model, hit.wholeFile, hit.end, hit.recap) }
        // Two sizes, small first. The newest assistant turn with a usage block is within the last few
        // kilobytes of a transcript that is being written *right now* — which is the only kind this reads —
        // and a session that is actually working rewrites its file faster than the mtime cache can help, so
        // this is the one read on the idle path that cannot be avoided and is worth doing at the right size.
        // The 512 KB fallback stays for the case the small window genuinely cannot answer: one enormous
        // tool_result as the last record, with the assistant turn before it.
        var reading: (series: [ContextSample], model: String?) = ([], nil)
        var wholeFile = false
        var end = ConversationEnd()
        var recap: LiveRecap?
        for window in [64 * 1024, 512 * 1024] {
            guard let tail = JSONL.tail(of: url, bytes: window) else {
                // A refused read says nothing about these bytes. Retry even if only permissions change.
                claudeTail[url.path] = nil
                return ([], nil, false, ConversationEnd(), nil)
            }
            reading = Self.assistantSeries(in: tail)
            end = Self.conversationEnd(tail)
            recap = RecapReader.newest(in: tail)
            wholeFile = FS.fileSize(url) <= Int64(window)
            if !reading.series.isEmpty { break }
            if wholeFile { break }
        }
        if let stamp { claudeTail[url.path] = (stamp, reading.series, reading.model, wholeFile, end, recap) }
        return (reading.series, reading.model, wholeFile, end, recap)
    }

    /// How the conversation in a Claude transcript's tail ends: stopped by its person, on an error, or neither.
    struct ConversationEnd: Sendable, Equatable {
        var finished = false
        var interrupted = false
        /// Claude Code's own word for the API error the last reply is (`error` on a record marked
        /// `isApiErrorMessage`): "server_error", "rate_limit"…
        var problem: String?
    }

    /// How the conversation in a Claude transcript's tail ends.
    ///
    /// Claude Code's session file says `idle` for a turn that finished, one its person stopped and one that died on
    /// an API error alike. The transcript tells them apart. Escape writes a user record whose text is "[Request
    /// interrupted by user]" (or "…for tool use]") — 49 of this Mac's transcripts hold one. An API error is written
    /// as an assistant record marked `isApiErrorMessage` with the error's kind in `error` — 71 transcripts hold
    /// one, and 8 of 441 end on it. The last user or assistant record decides, so an interruption three turns back
    /// says nothing about the turn that just ended; the bookkeeping records Claude writes after it (`cost-state`,
    /// `last-prompt`, `turn_duration`) are skipped.
    static func conversationEnd(_ tail: Data) -> ConversationEnd {
        var end = ConversationEnd()
        JSONL.forEachLine(in: tail, reversed: true) { line in
            guard let kind = JSONL.string(line, topLevelKey: "type"), kind == "user" || kind == "assistant",
                  let record = JSONL.object(line) else { return true }
            let text = TranscriptRecords.claudeText(record)
            if kind == "user" {
                end.interrupted = TurnEnding.claudeInterruption(text: text, at: nil, line: 0) != nil
            } else if record.bool("isApiErrorMessage") == true {
                // Read the way the Sessions column reads it — Claude Code's sentence before its `error` word — so one
                // ending is one kind live and in history: a lost connection's `server_error` had read "server error"
                // here, and an overload's `rate_limit` "usage or rate limit" (found by the independent review).
                end.problem = TurnEnding.liveCode(for: TurnEnding.claudeAPIError(record, text: text, line: 0))
            } else if kind == "assistant" {
                end.finished = record.dict("message")?.string("stop_reason") == "end_turn"
            }
            return false
        }
        return end
    }

    /// Whether that end is the person stopping the turn. See `conversationEnd`.
    static func endsInterrupted(_ tail: Data) -> Bool { conversationEnd(tail).interrupted }

    /// Every request in the last `bytes` of a Claude transcript, oldest first, with the model of the newest.
    ///
    /// This replaced a scan that stopped at the newest usage block, because the card now draws the shape of
    /// the last requests and not only their end point. Requests are grouped by `requestId` exactly as the
    /// indexer groups them (`SessionIndexer.parse`): a streamed request writes several assistant records
    /// carrying the same context, and one entry each would draw a flat run of duplicate bars.
    ///
    /// What it costs, over this Mac's 345 top-level transcripts in a reference reading the same 64 KB tail:
    /// median 0.113 ms against the old scan's 0.015 ms, p90 0.152 ms, worst 0.208 ms — 11 assistant records
    /// in the median tail rather than the one or two the old scan stopped at. That is +0.1 ms per live
    /// session per sample, and only on a sample where the transcript has moved, since the mtime cache above
    /// answers the rest: 3 ms of CPU per minute at the two-second cadence, against the 1.30 % of a core the
    /// whole sampler was measured at tonight.
    ///
    /// Internal rather than private so a fixture can drive it; it reads a file and nothing else.
    static func assistantSeries(in url: URL, bytes: Int) -> (series: [ContextSample], model: String?) {
        guard let tail = JSONL.tail(of: url, bytes: bytes) else { return ([], nil) }
        return assistantSeries(in: tail)
    }

    private static func assistantSeries(in tail: Data) -> (series: [ContextSample], model: String?) {
        var series: [ContextSample] = []
        var slot: [String: Int] = [:]
        var output: [String: Int] = [:]
        var model: String?
        JSONL.forEachLine(in: tail) { line in
            guard JSONL.string(line, topLevelKey: "type") == "assistant",
                  let o = JSONL.object(line), let m = o["message"] as? [String: Any], let u = m["usage"] as? [String: Any] else { return true }
            let c = TokenUsage.count(u.int("input_tokens")) + TokenUsage.count(u.int("cache_read_input_tokens")) + TokenUsage.count(u.int("cache_creation_input_tokens"))
            guard c > 0 else { return true }
            // A record with neither id is its own request rather than a duplicate of the last one: the two
            // ids are how the agent says "this is the same request", and their absence says nothing at all.
            let key = o.string("requestId") ?? m.string("id") ?? "record-\(series.count)"
            let out = TokenUsage.count(u.int("output_tokens"))
            if let i = slot[key] {
                // The indexer's streaming-placeholder rule, for the same reason: in the newer format the
                // non-final records of a request carry a placeholder and only the last one carries the
                // total, so a later record replaces an earlier one only when it reports at least as much
                // output. The position in the series never moves.
                if out >= (output[key] ?? 0) { series[i].tokens = c; output[key] = out }
            } else {
                slot[key] = series.count
                output[key] = out
                series.append(ContextSample(key: key, tokens: c))
            }
            model = m.string("model") ?? model
            return true
        }
        return (series, model)
    }

    /// Retain one extra reading during the merge so dropping the session's beginning is observable.
    /// An empty series has no established start yet, including after a failed first read.
    private static func updating<E: Equatable, K: Equatable>(_ series: LiveSeries<E>, with tail: [E],
                                                           wholeFile: Bool, id: (E) -> K) -> LiveSeries<E> {
        // A complete transcript is authoritative, including when it shrank or was replaced.
        if wholeFile {
            return LiveSeries(samples: Array(tail.suffix(liveSeriesLimit)), fromTail: tail.count > liveSeriesLimit)
        }
        var series = series
        if series.samples.isEmpty { series.fromTail = true }
        series.samples = appending(tail, to: series.samples, limit: liveSeriesLimit + 1, id: id)
        if series.samples.count > liveSeriesLimit {
            series.samples.removeFirst()
            series.fromTail = true
        }
        return series
    }

    /// Merges a freshly-read tail into the series held for a session.
    ///
    /// Consecutive samples read overlapping windows of the same growing file, so their tails share a run of
    /// entries: the overlap is the longest suffix of what is held whose ids are a prefix of the tail's, and
    /// the tail replaces it. Re-reading the same bytes therefore changes nothing — which is what makes a
    /// coarse or missed mtime tick cost one interval rather than a wrong shape — while a request that was
    /// still streaming when it was first read is corrected in place instead of being drawn twice. A session
    /// that wrote more than a window between two samples matches nothing and keeps both runs: a break in the
    /// series where a break really happened, rather than an interpolation across it.
    ///
    /// The oldest entries fall off the front at `limit`, so the series a card draws is the last stretch of a
    /// long session, never a truncation of its start pretending to be the whole.
    static func appending<E: Equatable, K: Equatable>(_ tail: [E], to held: [E], limit: Int, id: (E) -> K) -> [E] {
        guard !tail.isEmpty else { return held }
        guard !held.isEmpty else { return Array(tail.suffix(limit)) }
        // The usual idle reading is exactly the suffix already held. Reuse its array rather than building
        // ids, dropping the suffix and allocating the same series again on every sample.
        if held.count <= limit, tail.count <= held.count,
           tail.elementsEqual(held.suffix(tail.count)) { return held }
        // Only the tail's ids are materialised — the held series is up to `liveSeriesLimit` entries and this
        // runs on every sample of every live session, including the ones whose file has not moved.
        let tailIDs = tail.map(id)
        var overlap = 0
        for k in stride(from: Swift.min(held.count, tail.count), through: 1, by: -1) {
            let start = held.count - k
            if (0 ..< k).allSatisfy({ id(held[start + $0]) == tailIDs[$0] }) { overlap = k; break }
        }
        // A tail that reaches back past the held run's start. `tailOfClaudeTranscript` widens its window from
        // 64 KB to 512 KB when the newest record is one tool result larger than the small one, and the wider
        // read then begins with requests older than anything held: `[X, Y, Z]` against `[P … W, X, Y, Z]`.
        // No suffix of the one is a prefix of the other, so both runs were kept and `X, Y, Z` drawn twice —
        // context falling back to P and climbing again, which reads as a /compact that never happened. Found
        // by the held suffix's position inside the tail rather than at its head; only tried when the ordinary
        // overlap found nothing, so the path every other sample takes is unchanged.
        if overlap == 0 {
            for k in stride(from: held.count, through: 1, by: -1) {
                let start = held.count - k
                guard let j = tailIDs.firstIndex(of: id(held[start])), j > 0, j + k <= tail.count,
                      (0 ..< k).allSatisfy({ id(held[start + $0]) == tailIDs[j + $0] }) else { continue }
                // All of what is held is inside the tail, and the tail is the longer true run; otherwise the
                // held entries before the matched run come first and the tail's copies of them are dropped.
                var out: [E] = k == held.count ? tail : Array(held.dropLast(k)) + tail[j...]
                if out.count > limit { out.removeFirst(out.count - limit) }
                return out
            }
        }
        var out: [E] = Array(held.dropLast(overlap)) + tail
        if out.count > limit { out.removeFirst(out.count - limit) }
        return out
    }

    /// Codex's `id → thread_name` map, re-read only when the index file has moved.
    private func codexThreadNames(_ url: URL) -> [String: String] {
        let mtime = FS.modificationDate(url)
        if let mtime, let hit = codexNames, hit.mtime == mtime { return hit.names }
        guard let tail = JSONL.tail(of: url, bytes: 200_000) else {
            codexNames = nil
            return [:]
        }
        var names: [String: String] = [:]
        JSONL.forEachLine(in: tail) { l in
            if let o = JSONL.object(l), let id = o.string("id"), let n = o.string("thread_name") { names[id] = n }
            return true
        }
        if let mtime { codexNames = (mtime, names) }
        return names
    }

    /// How much of a Codex rollout one sample reads. The 300 newest rollouts here have a median size of
    /// 3.6 MB, so this is a tail for all but 25 of them, and it holds a median of 9 turn counters (p10 3,
    /// p90 21) — enough to seed a shape, not enough to be one, which is why the series accumulates.
    private static let codexTailBytes = 256 * 1024
    /// How far before the lock's creation a turn's start may be stamped and still be this writer's: `started_at`
    /// is in whole seconds.
    static let staleTurnSlack: TimeInterval = 2
    /// How many samples in a row may find no process holding a thread's lock before a recorded "working" is withheld.
    static let unheldLimit = 3

    /// The same for a Codex rollout: every context reading in its tail, oldest first.
    ///
    /// Walking the whole tail rather than stopping at the newest reading costs a median 0.040 ms against
    /// 0.005 ms, p90 0.094 ms, worst 0.245 ms over those 300 rollouts, and only when the file has moved.
    private func tailOfCodexRollout(_ url: URL, stamp: LiveTranscriptStamp?) -> (series: [CodexSessions.ContextReading], wholeFile: Bool) {
        if let stamp, let hit = codexTail[url.path], hit.stamp == stamp { return (hit.series, hit.wholeFile) }
        guard let tail = JSONL.tail(of: url, bytes: Self.codexTailBytes) else {
            codexTail[url.path] = nil
            return ([], false)
        }
        let series = CodexSessions.liveContextSeries(in: tail)
        let wholeFile = FS.fileSize(url) <= Int64(Self.codexTailBytes)
        if let stamp { codexTail[url.path] = (stamp, series, wholeFile) }
        return (series, wholeFile)
    }

    /// The newest turn event in a live rollout — started, completed or stopped — followed from where the last
    /// sample left off rather than searched for again (`CodexSessions.followTurn`). A file `stat` cannot answer
    /// for is read every time, as the tail is.
    private func turnOfCodexRollout(_ url: URL, stamp: LiveTranscriptStamp?) -> LiveTurn? {
        let held = codexTurns[url.path]
        if let stamp, let held, held.source == stamp { return held.turn }
        guard let cursor = CodexSessions.followTurn(rollout: url, from: held) else {
            // Not read. What was known stays known, and stays filed under the modification time it was read at,
            // so the next sample looks again: filed under the new one, a refused read of the bytes that held
            // `task_complete` left the thread "working" until the file next changed.
            return held?.turn
        }
        codexTurns[url.path] = cursor
        return cursor.turn
    }

    /// Rollouts found for threads the index has not met, by thread id — or, for one looked for and not found,
    /// when it was last looked for. Pruned to the threads that are open.
    private var codexFound: [String: (found: FoundRollout?, lookedAt: Date)] = [:]
    /// How many samples in a row have found no process holding each open thread's lock.
    private var codexUnheld: [String: Int] = [:]

    struct FoundRollout: Sendable, Equatable {
        var url: URL
        var cwd: String
        var spawned: Bool
        var parentID: String? = nil
    }

    /// The rollout of a thread the session index has no record of, looked for at most every six seconds.
    ///
    /// The index is built by a scan, and a scan runs at launch, on demand and when a config folder changes — not
    /// when Codex opens a thread. So the threads most likely to be live, the ones started since, had no record:
    /// their cards read "Running · last wrote 12 min ago" from the lock file's age, a file Codex never writes to,
    /// and none of their turns was ever announced.
    private func rolloutOfUnindexedThread(_ id: String, opened: Date, home: URL, now: Date) -> FoundRollout? {
        if let hit = codexFound[id] {
            if let found = hit.found { return found }
            // A new thread's rollout is written when its first turn starts, a moment after its lock: looked for
            // again every few samples, not every half minute, or its first turn reads "Running" for that long.
            if abs(now.timeIntervalSince(hit.lookedAt)) < 6 { return nil }
        }
        let found = Self.findRollout(threadID: id, opened: opened, home: home)
        codexFound[id] = (found, now)
        return found
    }

    /// Codex names a thread's rollout `rollout-<local date and time>-<thread id>.jsonl` and files it under
    /// `sessions/YYYY/MM/DD` of the day it was created, so a thread opened at `opened` is in that day's folder —
    /// or a neighbour's, across midnight or a time-zone change. Its first record, `session_meta`, carries the
    /// folder it runs in and whether another thread spawned it.
    ///
    /// A resumed thread keeps writing to the rollout of the day it was created, which can be months before the lock
    /// was taken; the index has no record of it when it was outside the History window at the last scan. Its id is
    /// a UUIDv7, which carries that creation time, so those days are looked in too (review, 2026-10-04).
    static func findRollout(threadID id: String, opened: Date, home: URL, calendar: Calendar = .current) -> FoundRollout? {
        // The folder names follow Codex's Gregorian date, regardless of the person's system calendar.
        // Keep the supplied time zone so the neighbouring-day search still covers local midnight.
        var rolloutCalendar = Calendar(identifier: .gregorian)
        rolloutCalendar.timeZone = calendar.timeZone
        let suffix = "-\(id).jsonl"
        var folders: [String] = []
        for around in [opened, uuidV7Date(id)].compactMap({ $0 }) {
            for offset in [0, -1, 1] {
                guard let day = rolloutCalendar.date(byAdding: .day, value: offset, to: around) else { continue }
                let parts = rolloutCalendar.dateComponents([.year, .month, .day], from: day)
                guard let year = parts.year, let month = parts.month, let dayOfMonth = parts.day else { continue }
                let folder = String(format: "sessions/%04d/%02d/%02d", year, month, dayOfMonth)
                if !folders.contains(folder) { folders.append(folder) }
            }
        }
        for path in folders {
            let folder = home.appending(path: path)
            for file in FS.children(of: folder) where file.lastPathComponent.hasPrefix("rollout-") && file.lastPathComponent.hasSuffix(suffix) {
                var found = FoundRollout(url: file, cwd: "", spawned: false)
                if let first = JSONL.firstLine(of: file), let meta = JSONL.object(first)?["payload"] as? [String: Any] {
                    found.cwd = meta.string("cwd") ?? ""
                    let spawn = ((meta["source"] as? [String: Any])?["subagent"] as? [String: Any])?["thread_spawn"] as? [String: Any]
                    found.parentID = meta.string("parent_thread_id") ?? spawn?.string("parent_thread_id")
                    found.spawned = found.parentID != nil || meta.string("thread_source") == "subagent"
                        || meta.string("source") == "subagent" || (meta["source"] as? [String: Any])?["subagent"] != nil
                }
                return found
            }
        }
        return nil
    }

    /// The creation time a version-7 UUID carries in its first 48 bits, in milliseconds since 1970; nil for any
    /// other id.
    static func uuidV7Date(_ id: String) -> Date? {
        let hex = id.filter { $0 != "-" }
        guard hex.count == 32, hex.dropFirst(12).first == "7", let millis = UInt64(hex.prefix(12), radix: 16) else { return nil }
        return Date(timeIntervalSince1970: Double(millis) / 1000)
    }

    /// One open Codex thread: its writer lock, and the rollout it writes to when that is known.
    private struct OpenThread {
        let id: String
        /// When the lock was created, which is when this writer opened the thread.
        let opened: Date
        let record: SessionRecord?
        let rollout: URL?
        let cwd: String
        let spawned: Bool
        let parentID: String?
        /// The last time anything was written: the rollout's clock, or the lock's when there is no rollout to ask.
        let activity: Date
    }

    private func codexSessions(procs: [LiveProcess], sessions: SessionIndex, now: Date) -> [LiveSession] {
        let home = codexHome ?? AgentKind.codex.homeDirectory
        // Old lock files can remain on disk for hours. An old one that a process still holds is live,
        // however: an idle thread can remain open for days without its rollout or its lock being written.
        //
        // The lock's own modification time is when the thread was opened, not when it last did anything: Codex takes
        // a flock on the empty file for as long as the thread's writer lives, never writes to it, and deletes it when
        // the writer closes (codex-rs `rollout/src/writer_lock.rs`). Read as activity, it dropped every thread open
        // for more than an hour from the runtime — with nine held by one running `codex`, Live Runtime said nothing
        // was running — and called a thread that was mid-turn "idle" once two minutes had passed since it opened.
        // What moves while a thread works is its rollout, so that is the clock; the lock's is the fallback for a
        // thread the index has not met yet, which is new.
        var openIDs: Set<String> = []
        let candidates: [OpenThread] = FS.children(of: home.appending(path: "thread-writer-locks"), includeHidden: false).compactMap { lock in
            let id = lock.deletingPathExtension().lastPathComponent
            guard lock.pathExtension == "lock", id.count >= 32, let opened = FS.modificationDate(lock) else { return nil }
            openIDs.insert(id)
            let record = sessions.record(id: "codex|\(id)")
            // Where the rollout is now, as the index finds it (`CodexSessions.rolloutFile`): the plain file Codex writes
            // to first. The index keeps the path of its last scan, and a thread resumed after Codex compressed its
            // rollout writes the plain file again and removes the `.zst` the index recorded — its card had no turn, no
            // "last wrote", the context from before the resume, and no ended-turn notice, until the next scan.
            var rollout = record.map { r -> URL in
                let recorded = r.transcriptPath.hasSuffix(".zst") ? String(r.transcriptPath.dropLast(4)) : r.transcriptPath
                return URL(fileURLWithPath: CodexSessions.rolloutFile(recorded, home: home))
            }.flatMap { FS.exists($0) ? $0 : nil }
            var cwd = record?.projectPath ?? ""
            var spawned = record?.isSubagent ?? false
            var parentID = record?.parentSessionId
            // A thread started since the last scan has no record yet; its rollout is found by its id (T81) — and so is
            // an indexed one whose rollout is nowhere the index last saw it.
            if rollout == nil, let found = rolloutOfUnindexedThread(id, opened: opened, home: home, now: now) {
                rollout = found.url
                if record == nil {
                    cwd = found.cwd
                    spawned = found.spawned
                    parentID = found.parentID
                }
            }
            let activity = max(opened, rollout.flatMap { FS.modificationDate($0) } ?? opened)
            return OpenThread(id: id, opened: opened, record: record, rollout: rollout, cwd: cwd, spawned: spawned, parentID: parentID, activity: activity)
        }
        let codexAgents = procs.filter { $0.agent == .codex && $0.role == .agent }.map(\.pid)
        let holders = codexAgents.isEmpty ? [:] : lockHolders(Set(candidates.map(\.id)), codexAgents)
        let locks = candidates.filter { holders[$0.id] != nil || now.timeIntervalSince($0.activity) < 3600 }
        var out: [LiveSession] = []
        var seen: Set<String> = []
        defer {
            codexTail = codexTail.filter { seen.contains($0.key) }
            codexSeries = codexSeries.filter { seen.contains($0.key) }
            codexTurns = codexTurns.filter { seen.contains($0.key) }
            codexFound = codexFound.filter { openIDs.contains($0.key) }
            codexUnheld = codexUnheld.filter { openIDs.contains($0.key) }
            if locks.isEmpty { codexNames = nil }
        }
        // The cleanup above must run even when the last writer lock has gone away. Previously this return
        // bypassed it and kept the final session's tails for the rest of Herdway's lifetime.
        guard !locks.isEmpty else { return [] }
        let names = codexThreadNames(home.appending(path: "session_index.jsonl"))
        // Which process runs each thread: the one holding its lock file open. Every card used to carry the pid of
        // whichever Codex process sorted first, and on this Mac (2026-10-02) that was `codex exec-server --remote`,
        // ChatGPT.app's bridge to cloud environments, while `lsof` showed both live threads' locks held by the
        // desktop `codex app-server` — "pid 19796" printed on two cards that process had nothing to do with. A thread
        // whose holder is not found shows no pid rather than a guessed one.
        for thread in locks {
            let id = thread.id
            let rec = thread.record
            let m = thread.activity
            // A context of 0 is not a context Codex reported; it is one Herdway failed to read. The indexed
            // value stands in only when it is a real number.
            var ctx: Int? = rec?.lastContextTokens.flatMap { $0 > 0 ? $0 : nil }
            var justCompacted = false
            let lastActivity = m
            var series = LiveSeries<Int>()
            var turn: LiveTurn?
            if let rollout = thread.rollout {
                let stamp = LiveTranscriptStamp(rollout)
                seen.insert(rollout.path)
                turn = turnOfCodexRollout(rollout, stamp: stamp)
                // A turn that started before this writer opened the thread is not the one running now. A Codex
                // that was killed mid-turn leaves `task_started` as its rollout's last word — 4 of the 400 newest
                // here end that way, 6 to 25 days old — and reopening such a thread read "Working · 6 d" until
                // its next event, then announced the next forty-second turn as six days of work.
                if let t = turn, t.phase == .working, let since = t.since, since < thread.opened.addingTimeInterval(-Self.staleTurnSlack) {
                    turn = nil
                }
                // Nor is a turn running in a thread no process holds. Codex removes a lock file only when its
                // writer closes cleanly (`writer_lock.rs`, in `Drop`), so one that was killed leaves the lock and
                // `task_started` as the last word: "Working" for up to the hour the lock is listed. A holder can be
                // unknown for a sample, so the state is withheld only once none has been found three times running.
                if holders[id] == nil { codexUnheld[id, default: 0] += 1 } else { codexUnheld[id] = nil }
                if turn?.phase == .working, (codexUnheld[id] ?? 0) >= Self.unheldLimit { turn = nil }
                let read = tailOfCodexRollout(rollout, stamp: stamp)
                if let newest = read.series.last {
                    ctx = newest.tokens
                    justCompacted = newest.justCompacted
                }
                // Codex stamps no id on a turn counter, so the overlap between two tails is found by value.
                // The one case values cannot separate is a run of equal readings — a thread that spent turns
                // without growing — where the longest match can take a new reading for one already held. That
                // drops a flat bar; it cannot invent one or move a height.
                series = Self.updating(codexSeries[rollout.path] ?? LiveSeries(), with: read.series.map(\.tokens),
                                       wholeFile: read.wholeFile, id: { $0 })
                codexSeries[rollout.path] = series
            }
            // The word in `status` follows the turn Codex recorded when the rollout holds one, and the older rule —
            // written to in the last two minutes — only when it holds none: a thread that had been thinking for
            // three minutes without writing read "idle", and one that finished a minute ago read "busy".
            let status = turn.map { $0.phase == .working ? "busy" : "idle" } ?? (now.timeIntervalSince(lastActivity) < 120 ? "busy" : "idle")
            out.append(LiveSession(agent: .codex, sessionId: id, pid: holders[id], name: names[id]?.nonEmpty ?? rec?.title.nonEmpty ?? "Untitled conversation", cwd: thread.cwd,
                                   projectAssociation: rec?.effectiveProjectAssociation ?? ProjectAssociation(location: .unknown, evidence: .unavailable), status: status,
                                   startedAt: rec?.startedAt, version: rec?.cliVersion, transcriptPath: thread.rollout?.path ?? rec?.transcriptPath, contextTokens: ctx, contextWindow: rec?.contextWindow ?? AgentKind.codex.defaultContextWindow,
                                   // What the card prints as "last wrote" is the rollout's own clock or nothing: the
                                   // lock's is when the thread was opened, and Codex never writes to it.
                                   usage: rec?.usage, costEstimate: rec?.costEstimate, lastActivity: thread.rollout.flatMap { FS.modificationDate($0) },
                                   model: rec?.primaryModel, isProcessAlive: holders[id] != nil || !codexAgents.isEmpty,
                                   contextJustCompacted: justCompacted, contextSeries: series.samples, contextSeriesFromTail: series.fromTail,
                                   turn: turn, spawned: thread.spawned))
            out[out.count - 1].parentSessionId = thread.parentID
        }
        return out
    }

    /// Whether this sample lists every process on the Mac, or only the agent trees the last full pass found.
    ///
    /// Named as a function so the cadence can be asserted without running a sample: a sample reads the user's
    /// own live-session files, and a test that does that is a test about this Mac on the day it was run.
    /// The first sample of a process is always full — there is no tree list to ask about yet — and `force`
    /// takes one whatever the clock says, because the scan's runtime phase and the re-sample after a Quit are
    /// both questions about the whole machine.
    static func wantsFullList(force: Bool, lastFull: Date?, now: Date, interval: TimeInterval = fullListInterval) -> Bool {
        if force { return true }
        guard let lastFull else { return true }
        return now < lastFull || now.timeIntervalSince(lastFull) >= interval
    }

    /// The agent a process is the root of, if any, from its executable, its command line and, when the kernel gave
    /// them, its arguments.
    ///
    /// `executable` is argv[0] read whole (`LiveProcess.executable`); it used to be the command line's first word,
    /// which cut any program under a folder with a space in its name — such as `~/Library/Application Support/Claude/
    /// claude-code/<version>/claude`, where by the 2026-09-30 bug hunt's account Claude Desktop keeps the Claude Code it
    /// runs (not verifiable here: Claude Desktop is not installed on this Mac) — at its first space, so it was never
    /// an agent.
    static func agent(executable: String, command cmd: String, arguments argv: [String]? = nil) -> AgentKind? {
        let base = Self.baseName(executable)
        switch base {
        case "claude": return .claude
        case "codex": return Self.isCodexDaemonCommand(cmd, arguments: argv) ? nil : .codex
        // `agy agentapi …` and `language_server agentapi …` (the `bin/agentapi` shim Antigravity installs) are a helper
        // an automation or an agent calls, not an agent.
        // `agy --bg-updater` is the update check `agy` spawns at launch ("Spawned background update process with PID %d",
        // 1.2.14), which can outlive it.
        case "agy":
            let args = (argv ?? Self.words(cmd)).dropFirst()
            return args.first == "agentapi" || args.contains("--bg-updater") ? nil : .antigravity
        case "opencode": return .opencode
        case "copilot": return Self.isAWSCopilot(cmd, arguments: argv) ? nil : .copilot
        case "cursor-agent": return .cursor
        default: break
        }
        if base.hasPrefix("language_server"), (argv ?? Self.words(cmd)).dropFirst().first != "agentapi",
           Self.isAntigravityLanguageServer(executable: executable, arguments: argv ?? Self.words(cmd)) { return .antigravity }
        let mentionsCodex = Self.contains(cmd, "codex")
        if mentionsCodex {
            if cmd.contains("/Resources/codex ") || cmd.contains("/Resources/codex\"") || cmd.hasSuffix("/Resources/codex") { return .codex }
            // What runs `app-server` has to be a Codex binary. On the two words alone, `grep codex app-server` —
            // or any shell whose command line held both — was a Codex agent, and as the only Codex root it marked
            // every recent thread's process alive.
            if cmd.contains("app-server"), Self.runsCodexBinary(cmd, base: base), !Self.isCodexDaemonCommand(cmd, arguments: argv) { return .codex }
        }
        if base == "node" || base == "bun" {
            if cmd.contains("/claude/cli.js") || cmd.contains("@anthropic-ai/claude-code") { return .claude }
            if mentionsCodex, cmd.contains("@openai/codex") { return .codex }
            // The package, not one that begins with its name: `@github/copilot-language-server` is what Neovim and Zed run under node.
            if Self.mentionsPackage(cmd, "@github/copilot") { return .copilot }
            if cmd.contains("opencode") && cmd.contains("bin") { return .opencode }
        }
        return nil
    }

    /// Helper binaries an agent starts that are not agents themselves, labelled `helper` under their agent.
    ///
    /// `codex-code-mode-host` is started and owned by `codex app-server` (codex-rs rust-v0.160.0
    /// `app-server/src/code_mode_host.rs`, "Start and own the default local code-mode host"; on this Mac, 2026-10-02,
    /// it ran as a child of ChatGPT.app's app-server). It was matched as a Codex agent of its own, so the table listed
    /// it as a second agent — and as the lowest pid it could become the one every Codex card named.
    static let helperBases: Set<String> = ["crashpad_handler", "browser_crashpad_handler", "codex-code-mode-host"]

    /// `codex app-server daemon …`: the lifecycle commands of Codex's managed app-server, including its detached
    /// updater (`codex app-server daemon pid-update-loop`, codex-rs rust-v0.160.0 `app-server-daemon/src/backend/pid.rs`
    /// and `update_loop.rs`), which on this Mac has run since 2026-09-28 with ppid 1. None of them runs a thread: the
    /// server the updater starts (`codex app-server --listen unix://`) does, and that one stays an agent.
    static func isCodexDaemonCommand(_ cmd: String, arguments argv: [String]?) -> Bool {
        let words = argv ?? Self.words(cmd)
        guard let i = words.firstIndex(of: "app-server") else { return false }
        return words[(i + 1)...].first { !$0.hasPrefix("-") } == "daemon"
    }

    /// The command line split at spaces — the only reading a `ps` row allows. A path with a space in it comes apart,
    /// so whatever is decided from these words fails for it rather than matching something else.
    static func words(_ cmd: String) -> [String] {
        cmd.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
    }

    /// The script a `node` (or `bun`) command line runs: the first argument after the interpreter's own options, with
    /// the value of an option that takes one skipped. Nil for inline code (`-e`, `-p`), which runs no script.
    static func nodeScript(_ argv: [String]) -> String? {
        let takesValue: Set<String> = ["-r", "--require", "--import", "--loader", "--experimental-loader", "-C", "--conditions",
                                       "--title", "--env-file", "--env-file-if-exists", "--input-type", "--inspect-port", "--watch-path"]
        let inline: Set<String> = ["-e", "--eval", "-p", "--print"]
        var i = 1
        while i < argv.count {
            let a = argv[i]
            if a == "--" { return i + 1 < argv.count ? argv[i + 1] : nil }
            if inline.contains(a) { return nil }
            if a.hasPrefix("-") { i += takesValue.contains(a) ? 2 : 1; continue }
            // `bun run <script>`: the subcommand is not the script.
            if a == "run", i == 1, Self.baseName(argv[0]) == "bun" { i += 1; continue }
            return a
        }
        return nil
    }

    /// Whether a `language_server` process is Antigravity's: the one inside its app — `Antigravity.app/Contents/Resources/bin/
    /// language_server` in 2.18.1, `…/extensions/antigravity/bin/language_server_macos_arm` before 2.0 (both in this Mac's
    /// `ps` and logs) — or any started with an Antigravity data folder (`--app_data_dir antigravity`, the flag every
    /// product passes). Windsurf's language server shares the name and is neither.
    static func isAntigravityLanguageServer(executable: String, arguments argv: [String]) -> Bool {
        if executable.contains("/Antigravity.app/") || executable.contains("/Antigravity IDE.app/") { return true }
        for (i, a) in argv.enumerated() {
            let value: String? = a == "--app_data_dir" ? (i + 1 < argv.count ? argv[i + 1] : nil)
                : a.hasPrefix("--app_data_dir=") ? String(a.dropFirst("--app_data_dir=".count)) : nil
            if let value, AntigravityLayout.dataFolderNames.contains(URL(fileURLWithPath: value).lastPathComponent) { return true }
        }
        return false
    }

    /// Whether an agent of `kind` is an ancestor of `p`: what makes `p` part of that agent's session rather than a
    /// session of its own. Bounded, because a parent table read from two instants can hold a cycle.
    static func hasAgentAbove(_ p: LiveProcess, ofKind kind: AgentKind, in procs: [Int32: LiveProcess],
                              ignoring: (LiveProcess) -> Bool = { _ in false }) -> Bool {
        var current = p.ppid
        for _ in 0..<64 {
            guard current > 1, current != p.pid, let above = procs[current] else { return false }
            if above.role == .agent, above.agent == kind, !ignoring(above) { return true }
            current = above.ppid
        }
        return false
    }

    /// Whether `cmd` names the npm package `name` itself: the name followed by a path separator, a space, a quote or the end.
    static func mentionsPackage(_ cmd: String, _ name: String) -> Bool {
        var from = cmd.startIndex
        while let r = cmd.range(of: name, range: from..<cmd.endIndex) {
            guard let next = cmd[r.upperBound...].first else { return true }
            if next == "/" || next == " " || next == "\"" || next == "'" { return true }
            from = r.upperBound
        }
        return false
    }

    /// Whether the process's own executable is a Codex binary. The first token is cut at a space, so a binary
    /// under a folder with one in its name (`…/Application Support/…/codex`) is recognised by the path leading
    /// to it: from the start of the line to `/codex `, with no option on the way.
    static func runsCodexBinary(_ cmd: String, base: String) -> Bool {
        if Self.contains(base, "codex") { return true }
        guard cmd.hasPrefix("/"), let binary = cmd.range(of: "/codex ") else { return false }
        return !cmd[..<binary.lowerBound].contains(" -")
    }

    /// The interpreters an MCP server is usually launched through.
    static let interpreterBases: Set<String> = ["npx", "uvx", "node", "python", "python3", "bun", "deno", "uv"]

    /// MCP-looking processes whose parent is gone. When an agent exits without stopping its stdio servers, macOS re-parents them
    /// to launchd (ppid 1); a server whose parent is any live process (an agent, an IDE, a terminal) is not an orphan.
    /// Servers matched to a configured entry are labelled with its name and agent; the rest are recognised by name only.
    static func orphans(in procs: [LiveProcess], servers: [MCPServerRecord], selfPid: Int32,
                        readsStdinFromAChannel: (Int32) -> Bool = ProcessMonitor.readsStdinFromAChannel) -> [LiveProcess] {
        var throwaway = MCPClassifier()
        return orphans(in: procs, servers: servers, selfPid: selfPid, classifier: &throwaway, readsStdinFromAChannel: readsStdinFromAChannel)
    }

    /// The same, with a classifier that survives between samples.
    ///
    /// The loop used to run every expensive test on every re-parented process, and on macOS almost everything
    /// is re-parented: `ppid == 1` is the norm for app helpers and XPC services, so 2,307 of this Mac's 2,791
    /// processes reached a Foundation `URL` allocation, a grapheme-by-grapheme tokenisation of the whole
    /// command line, a `lowercased()` copy of it, a rebuild of the server list, and two Unicode `contains` per
    /// configured server — about 65 ms per sample, thirty times a minute, for a set containing zero MCP
    /// servers. The order is inverted here: one byte-level gate first, and the expensive tests only on what
    /// survives it.
    ///
    /// The gate must include the configured servers' own needles. `matched != nil` is a superset condition —
    /// a server at `/opt/homebrew/bin/context7-server` names no interpreter and contains no "mcp" — so a gate
    /// that only knew about interpreters and the word "mcp" would silently stop reporting it.
    ///
    /// Re-parented is not orphaned: every GUI app and launchd job has ppid 1. What an orphaned stdio server
    /// still has is the channel its agent spoke to it on — a pipe (Codex) or a Unix socket (Bun, libuv) on fd 0 —
    /// where an app, a `brew services` daemon or Chrome's crash handler reads /dev/null. Without that test a
    /// configured `mcp-filesystem-server /Users/me` matched 159 processes on this Mac by the folder alone, and an
    /// `MCPJam` app or an `mcp-proxy` service would be listed too, each with Quit beside it.
    static func orphans<C: Collection>(in procs: C, servers: [MCPServerRecord], selfPid: Int32,
                                       classifier: inout MCPClassifier,
                                       readsStdinFromAChannel: (Int32) -> Bool = ProcessMonitor.readsStdinFromAChannel) -> [LiveProcess]
    where C.Element == LiveProcess {
        // Only parent membership is needed here. Copying the full process dictionary duplicated every
        // command line during each whole-machine pass, even though the answer was one pid lookup.
        let knownPids = Set(procs.map(\.pid))
        let stdio = servers.filter { $0.transport == .stdio }
        classifier.adopt(servers: stdio)
        var out: [LiveProcess] = []
        for var p in procs where p.agent == nil && p.pid != selfPid {
            // Never cached: this is the part that actually changes.
            guard p.ppid <= 1 || !knownPids.contains(p.ppid) else { continue }
            let verdict = classifier.verdict(pid: p.pid, command: p.command, executable: p.executable, arguments: p.arguments, servers: stdio)
            guard verdict.looksLikeMCP, readsStdinFromAChannel(p.pid) else { continue }
            p.role = .mcpServer; p.isOrphan = true; p.matchedMCPServer = verdict.serverName; p.agent = verdict.agent
            out.append(p)
        }
        // The pid breaks the tie: `procs` arrives from a dictionary, so two servers holding the same resident
        // size swapped rows between samples.
        return out.sorted { ($0.rssBytes, $1.pid) > ($1.rssBytes, $0.pid) }
    }

    /// Whether a command line is an MCP server, and which configured one — remembered per (pid, command).
    ///
    /// Keyed on the pair rather than the pid, so a recycled pid running something else misses and is judged
    /// again, and a recycled pid running the same command gets the same answer by construction. Cleared
    /// whenever the configured servers change, or a rescan that adds a server would keep every stale
    /// "not an MCP server" verdict and the new one would never be reported.
    struct MCPClassifier: Sendable {
        struct Verdict: Sendable, Hashable {
            var looksLikeMCP = false
            var serverName: String?
            var agent: AgentKind?
        }

        private var byPid: [Int32: (command: String, verdict: Verdict)] = [:]
        private var fingerprint = ""
        /// Every string that could make the configured-server clause true, as bytes, so the gate can scan for
        /// them without allocating.
        private var needles: [[UInt8]] = []
        /// The program names a configured server is started as — its command as written and as resolved — for the
        /// gate. A server configured as `context7-server` runs as exactly that: no interpreter, no "mcp", and not the
        /// resolved path the needles hold, so without this the gate turned its orphan away before it was judged.
        private var launchNames: Set<String> = []
        private(set) var hits = 0
        private(set) var misses = 0
        var count: Int { byPid.count }

        init() {}

        /// Notices a change in the configured servers and starts again if there is one.
        mutating func adopt(servers: [MCPServerRecord]) {
            // The command as written is part of it: `launchedAs` compares argv[0] with it.
            let fp = servers.map { "\($0.name)|\($0.agent.rawValue)|\($0.command ?? "")|\($0.resolvedCommand ?? "")|\($0.args.joined(separator: "\u{1}"))" }
                .sorted().joined(separator: "\u{2}")
            guard fp != fingerprint else { return }
            fingerprint = fp
            byPid.removeAll()
            needles = servers.flatMap { s -> [String] in
                var n: [String] = []
                if let a = s.args.first(where: { $0.contains("/") && !$0.hasPrefix("-") }), a.count > 3 { n.append(a) }
                if let pkg = s.args.first(where: { $0.contains("@") || $0.hasPrefix("mcp") || $0.hasSuffix("-mcp") || $0.contains("-mcp-") }), pkg.count > 4 { n.append(pkg) }
                if s.args.allSatisfy({ !$0.contains("/") && !$0.contains("@") }), let r = s.resolvedCommand, !r.isEmpty { n.append(r) }
                return n
            }.map { Array($0.utf8) }
            launchNames = Set(servers.flatMap { [$0.command, $0.resolvedCommand].compactMap { $0.map(ProcessMonitor.baseName) } }.filter { !$0.isEmpty })
        }

        mutating func verdict(pid: Int32, command: String, executable: String, arguments: [String]? = nil, servers: [MCPServerRecord]) -> Verdict {
            if let e = byPid[pid], e.command == command { hits += 1; return e.verdict }
            misses += 1
            let v = Self.judge(command: command, executable: executable, arguments: arguments, servers: servers, needles: needles, launchNames: launchNames)
            byPid[pid] = (command, v)
            return v
        }

        mutating func prune(alive: Set<Int32>) {
            byPid = byPid.filter { alive.contains($0.key) }
        }

        /// The gate, then the original tests on whatever survives it.
        static func judge(command: String, executable: String, arguments: [String]? = nil, servers: [MCPServerRecord],
                          needles: [[UInt8]], launchNames: Set<String> = []) -> Verdict {
            let base = ProcessMonitor.baseName(executable)
            let plausible = ProcessMonitor.interpreterBases.contains(base)
                || ProcessMonitor.contains(base, "mcp")
                || ProcessMonitor.contains(command, "mcp")
                || ProcessMonitor.contains(command, "modelcontextprotocol")
                || needles.contains { ProcessMonitor.contains(command, $0) }
                || launchNames.contains(base)
            guard plausible else { return Verdict() }
            let matched = ProcessMonitor.bestDistinctiveMatch(servers, command: command, agent: nil)
                ?? servers.first { ProcessMonitor.launchedAs($0, command: command, arguments: arguments) }
                ?? servers.first { s in
                    // The bare command only identifies a server that has nothing more specific to offer.
                    guard s.args.allSatisfy({ !$0.contains("/") && !$0.contains("@") }), let r = s.resolvedCommand else { return false }
                    return command.hasPrefix(r + " ") || command == r
                }
            let looksLikeMCP = matched != nil || ProcessMonitor.contains(base, "mcp")
                || ProcessMonitor.contains(command, "modelcontextprotocol")
                || (ProcessMonitor.interpreterBases.contains(base)
                    && ProcessMonitor.argumentsAfterProgram(command, arguments).contains { ProcessMonitor.contains($0, "mcp") && !$0.hasPrefix("-") })
            guard looksLikeMCP else { return Verdict() }
            return Verdict(looksLikeMCP: true, serverName: matched?.name, agent: matched?.agent)
        }
    }

    // MARK: - Byte-level string helpers
    //
    // Every one of these replaces a Foundation call that ran once per process on the machine, thirty times a
    // minute. `String.contains` is Unicode-canonical and `URL(fileURLWithPath:)` allocates; neither is needed
    // to decide whether a POSIX command line mentions "codex".

    /// The command line's first whitespace-delimited token, without splitting the rest of it.
    static func firstToken(_ s: String) -> Substring {
        s[s.startIndex..<(s.firstIndex(where: { $0 == " " || $0 == "\t" }) ?? s.endIndex)]
    }

    /// The AWS Copilot CLI is also called `copilot`, and `copilot svc logs --follow` was listed as a running GitHub Copilot agent. Its
    /// commands are named words — `svc`, `env`, `app`, `job`, `task`, `pipeline`, `deploy`, `init`, `storage`, `secret` — where GitHub's
    /// takes flags, a prompt or nothing.
    static func isAWSCopilot(_ cmd: String, arguments argv: [String]? = nil) -> Bool {
        let words = argv ?? Self.words(cmd)
        guard let i = words.firstIndex(where: { baseName($0) == "copilot" }), i + 1 < words.count else { return false }
        return ["svc", "env", "app", "job", "task", "pipeline", "deploy", "init", "storage", "secret"].contains(words[i + 1])
    }

    /// The arguments after the program: the kernel's argv when the sampler read it, where an argument with a space in
    /// it is one argument, and the `ps` line's words otherwise.
    static func argumentsAfterProgram(_ command: String, _ argv: [String]?) -> [String] {
        if let argv { return Array(argv.dropFirst()) }
        return Array(HookScanner.tokenize(command).dropFirst())
    }

    /// The last path component, matching `URL(fileURLWithPath:).lastPathComponent` for the shapes a command
    /// line produces: trailing slashes are ignored, a path with no slash is its own basename, and an empty
    /// string stays empty.
    static func baseName(_ path: String) -> String {
        var end = path.endIndex
        while end > path.startIndex, path[path.index(before: end)] == "/" { end = path.index(before: end) }
        guard end > path.startIndex else { return path.isEmpty ? "" : "/" }
        var start = end
        while start > path.startIndex, path[path.index(before: start)] != "/" { start = path.index(before: start) }
        return String(path[start..<end])
    }

    /// Whether `argument` appears in a `ps` command line as a whole argument: bounded by the ends of the line or
    /// by spaces, which is how `ps` joins argv. An argument that itself holds spaces still matches.
    static func containsArgument(_ command: String, _ argument: String) -> Bool {
        let hay = Array(command.utf8), needle = Array(argument.utf8)
        guard !needle.isEmpty, needle.count <= hay.count else { return false }
        var i = 0
        while i + needle.count <= hay.count {
            if hay[i] == needle[0], hay[i..<(i + needle.count)].elementsEqual(needle),
               i == 0 || hay[i - 1] == UInt8(ascii: " "),
               i + needle.count == hay.count || hay[i + needle.count] == UInt8(ascii: " ") { return true }
            i += 1
        }
        return false
    }

    /// ASCII case-insensitive substring search over UTF-8 bytes.
    static func contains(_ haystack: some StringProtocol, _ needle: String) -> Bool {
        contains(haystack, Array(needle.utf8))
    }

    static func contains(_ haystack: some StringProtocol, _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty else { return true }
        func lower(_ b: UInt8) -> UInt8 { b >= 65 && b <= 90 ? b + 32 : b }
        let n = needle.map(lower)
        var window: [UInt8] = []
        window.reserveCapacity(n.count)
        var matched = 0
        for raw in haystack.utf8 {
            let b = lower(raw)
            // Straightforward scan with a restart on mismatch; command lines are short and the needles are
            // shorter, so the quadratic worst case never appears in practice.
            if b == n[matched] {
                matched += 1
                window.append(b)
                if matched == n.count { return true }
            } else if matched > 0 {
                window.append(b)
                var shift = 1
                while shift < window.count {
                    let tail = window[shift...]
                    if tail.count <= n.count && Array(tail) == Array(n[0..<tail.count]) { break }
                    shift += 1
                }
                window.removeFirst(min(shift, window.count))
                matched = window.count
                if matched == n.count { return true }
            }
        }
        return false
    }

    /// Whether fd 0 of `pid` is a pipe or a Unix-domain socket: two `proc_pidfdinfo` calls, no allocation, and
    /// false for a process that has gone or belongs to someone else.
    static func readsStdinFromAChannel(_ pid: Int32) -> Bool {
        var pipe = pipe_fdinfo()
        let pipeBytes = withUnsafeMutableBytes(of: &pipe) { proc_pidfdinfo(pid, 0, PROC_PIDFDPIPEINFO, $0.baseAddress, Int32($0.count)) }
        if pipeBytes == Int32(MemoryLayout<pipe_fdinfo>.size) { return true }
        var socket = socket_fdinfo()
        let socketBytes = withUnsafeMutableBytes(of: &socket) { proc_pidfdinfo(pid, 0, PROC_PIDFDSOCKETINFO, $0.baseAddress, Int32($0.count)) }
        return socketBytes == Int32(MemoryLayout<socket_fdinfo>.size) && socket.psi.soi_family == AF_UNIX
    }

    /// Whether a process's command line carries an argument that names this server specifically: a script
    /// path or a package, rather than the interpreter every server shares.
    ///
    /// A path counts only as a whole argument. As a substring, a server given a folder — `/Users/me`, a repository
    /// — was "found" in every command line that ran anything beneath it.
    /// The rows in the order the table draws them: each process under the one that started it, depth first, siblings
    /// by pid, the top of each tree by agent and pid. `RuntimeView` indents a row by its depth in this order, and sorted
    /// by depth across a whole agent two branches interleaved — `uvx alpha-server` drawn under the second `claude`, not
    /// its own. A row whose parent is not listed starts a tree of its own.
    static func treeOrder(_ processes: [LiveProcess]) -> [LiveProcess] {
        let byPid = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var kids: [Int32: [Int32]] = [:]
        for p in processes where p.ppid != p.pid && byPid[p.ppid] != nil { kids[p.ppid, default: []].append(p.pid) }
        var out: [LiveProcess] = [], placed = Set<Int32>()
        func place(_ pid: Int32) {
            guard let p = byPid[pid], placed.insert(pid).inserted else { return }
            out.append(p)
            for child in (kids[pid] ?? []).sorted() { place(child) }
        }
        let rank = { (p: LiveProcess) in (p.agent?.rawValue ?? "", p.pid) }
        for top in processes.filter({ byPid[$0.ppid] == nil || $0.ppid == $0.pid }).sorted(by: { rank($0) < rank($1) }) { place(top.pid) }
        // A loop of parents, which a pid reused mid-sample can make, has no top: its rows keep the old order.
        for p in processes.sorted(by: { (rank($0).0, $0.depth, $0.pid) < (rank($1).0, $1.depth, $1.pid) }) where !placed.contains(p.pid) { place(p.pid) }
        return out
    }

    /// Of the servers whose distinctive argument a process carries, the one it is: the walked agent's own first, then the
    /// one more of whose configured arguments it carries whole. An npm package is a server's distinctive argument and two
    /// servers can run one — `server-filesystem` for `~/docs` in Claude Code and for `~/code` in Codex — and the first in
    /// the inventory named both: Codex's process, and every process under it, under Claude Code's server.
    static func bestDistinctiveMatch(_ servers: [MCPServerRecord], command: String, agent: AgentKind?) -> MCPServerRecord? {
        let matches = servers.filter { matchesDistinctiveArg($0, command: command) }
        guard matches.count > 1 else { return matches.first }
        func carried(_ s: MCPServerRecord) -> Int { s.args.filter { !$0.hasPrefix("-") && containsArgument(command, $0) }.count }
        let ranked = matches.enumerated().map { (server: $0.element, key: ($0.element.agent == agent ? 1 : 0, carried($0.element), -$0.offset)) }
        return ranked.max { $0.key < $1.key }?.server
    }

    static func matchesDistinctiveArg(_ s: MCPServerRecord, command: String) -> Bool {
        if let scriptArg = s.args.first(where: { $0.contains("/") && !$0.hasPrefix("-") }), scriptArg.count > 3, containsArgument(command, scriptArg) { return true }
        if let pkg = s.args.first(where: { $0.contains("@") || $0.hasPrefix("mcp") || $0.hasSuffix("-mcp") || $0.contains("-mcp-") }), pkg.count > 4, command.contains(pkg) { return true }
        return false
    }

    /// Whether a process was started as this server's configured command line: argv[0] is the configured command —
    /// as written, or as the login PATH resolves it — and the arguments after it are exactly the configured ones.
    ///
    /// An agent starts a stdio server with the command as configured: Codex passes it to `Command::new` unchanged on
    /// Unix (codex-rs rust-v0.160.0 `rmcp-client/src/stdio_server_launcher.rs` and `program_resolver.rs`), and Claude
    /// Code 2.1.287's `StdioClientTransport` spawns `command` with `args` and `shell: false` (read from its binary). So a
    /// server set up as `uvx some-server` or `context7-server` runs with argv[0] `uvx` or `context7-server`, and
    /// `resolvedCommand` — the absolute path Herdway finds for it — never matched: such a server was an unnamed child in
    /// the live tree, and an orphan nothing could name. Every argument is compared, not only the command: two `uvx`
    /// servers share argv[0], and a match on the command alone would label every `uvx` child as whichever came first in
    /// the config. Arguments are compared as written, so one holding a `${VAR}` the agent expands does not match here,
    /// rather than matching anything.
    static func launchedAs(_ s: MCPServerRecord, command: String, arguments: [String]?) -> Bool {
        guard let configured = s.command, !configured.isEmpty else { return false }
        var heads = [configured]
        if let r = s.resolvedCommand, !r.isEmpty, r != configured { heads.append(r) }
        if let argv = arguments, let first = argv.first {
            return heads.contains(first) && Array(argv.dropFirst()) == s.args
        }
        // A `ps` line is argv joined with single spaces, which is how the configured line is joined here.
        return heads.contains { command == ([$0] + s.args).joined(separator: " ") }
    }

    /// Programs that start an MCP server rather than serve: package runners and shells.
    static let launcherBases: Set<String> = ["npx", "npm", "pnpm", "pnpx", "yarn", "bunx", "uvx", "uv", "pipx", "sh", "bash", "zsh", "dash", "env"]

    /// Whether a process is a launcher, read from its program — or, for `node` and `bun`, from the script they run,
    /// since an `npx` that has not renamed itself is `node …/bin/npx`.
    static func isLauncher(_ p: LiveProcess) -> Bool {
        let base = baseName(p.executable)
        if launcherBases.contains(base) { return true }
        guard base == "node" || base == "bun", let script = nodeScript(p.arguments ?? words(p.command)) else { return false }
        return launcherBases.contains(baseName(script))
    }

    /// Which of `pids` holds each of these Codex threads' writer locks open.
    ///
    /// A Codex writer opens `<CODEX_HOME>/thread-writer-locks/<thread id>.lock`, takes `try_lock` on it and keeps the
    /// file open until the thread closes, then deletes it (codex-rs rust-v0.160.0 `rollout/src/writer_lock.rs`,
    /// `WriterLockGuard`). So the process with that file open runs the thread; `lsof` on this Mac showed both live
    /// threads' locks open in ChatGPT.app's `codex app-server` (2026-10-02). Matched on the file's folder and name rather
    /// than its whole path, because the kernel reports the path a symlinked `~/.codex` resolves to.
    ///
    /// One call per candidate and one per vnode it has open: the desktop app-server had 66 descriptors, 12 of them
    /// vnodes, and the scan over this Mac's five Codex agent processes measured 0.087 ms (`swiftc -O`, 2026-10-02).
    /// Another Codex process can open a lock for a moment to test it (`remove_stale_thread_locks`); if two candidates
    /// hold one, the lower pid is taken, so the answer does not depend on the order the kernel lists them in.
    static func writerLockHolders(ids: Set<String>, among pids: [Int32]) -> [String: Int32] {
        openFileHolders(among: ids.isEmpty ? [] : pids) { path in
            writerLockThread(path).flatMap { ids.contains($0) ? $0 : nil }
        }
    }

    static func openFileHolders(among pids: [Int32], matching key: (String) -> String?) -> [String: Int32] {
        var out: [String: Int32] = [:]
        for pid in pids where pid > 0 {
            let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard bytes > 0 else { continue }
            // Room for descriptors opened between the two calls.
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / MemoryLayout<proc_fdinfo>.stride + 16)
            let filled = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
            guard filled > 0 else { continue }
            for fd in fds.prefix(Int(filled) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                var info = vnode_fdinfowithpath()
                let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                guard withUnsafeMutableBytes(of: &info, { proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, $0.baseAddress, size) }) == size else { continue }
                let path = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                guard let id = key(path) else { continue }
                out[id] = min(out[id] ?? pid, pid)
            }
        }
        return out
    }

    /// The thread id of a path that is a Codex writer lock: `…/thread-writer-locks/<id>.lock`.
    static func writerLockThread(_ path: String) -> String? {
        let parts = path.split(separator: "/")
        guard parts.count >= 2, parts[parts.count - 2] == "thread-writer-locks", parts[parts.count - 1].hasSuffix(".lock") else { return nil }
        let id = parts[parts.count - 1].dropLast(".lock".count)
        return id.isEmpty ? nil : String(id)
    }

    struct PSRow: Sendable {
        let pid: Int32; let ppid: Int32; let cpu: Double; let rss: Int64; let elapsed: TimeInterval
        /// argv joined with spaces, as `ps` prints it. What a row is listed and identified by (`ProcessIdentity`).
        let args: String
        /// argv as the kernel holds it (KERN_PROCARGS2), so where each argument ends is known. Nil from `ps`.
        let argv: [String]?
        /// The path `execve` was given. Nil from `ps`.
        let execPath: String?

        init(pid: Int32, ppid: Int32, cpu: Double, rss: Int64, elapsed: TimeInterval, args: String,
             argv: [String]? = nil, execPath: String? = nil) {
            self.pid = pid; self.ppid = ppid; self.cpu = cpu; self.rss = rss; self.elapsed = elapsed; self.args = args
            self.argv = argv; self.execPath = execPath
        }

        /// The program the row runs: argv[0] read whole when the kernel gave it, the first word of a `ps` line otherwise.
        var executable: String {
            if let argv { return ProcessMonitor.executable(argv: argv, execPath: execPath) }
            return ProcessMonitor.psExecutable(args)
        }
    }

    /// The program a process runs, from its kernel argv.
    ///
    /// argv[0] is what the parent named, and read whole it keeps the spaces a path can hold: 88 of this Mac's processes
    /// on 2026-10-02 had one (`…/Codex (Renderer).app/Contents/MacOS/Codex (Renderer)`), every one equal to its exec
    /// path. The exception is a process that has set `process.title`: Node then writes the title over argv — npm's
    /// `npm exec @scope/server /Users/me/My Folder` became argv[0] whole, with every later argument emptied (node 26.3.0
    /// on this Mac), while the exec path, which sits before argv, kept `/opt/homebrew/bin/node`. A spaced argv[0] that
    /// is not the exec path is such a title, and its first word is the program, as `ps` always read it.
    static func executable(argv: [String], execPath: String?) -> String {
        guard let first = argv.first, !first.isEmpty else { return execPath ?? "" }
        if !first.contains(" ") || first == execPath { return first }
        return String(firstToken(first))
    }

    /// The program of a row read through `ps`, which joins argv with spaces and cannot say where a path with a space
    /// in it ends. The first word, as always — except for the one install location an agent is known to run from
    /// that contains a space, where the path is recognised whole.
    ///
    /// That location is Claude Desktop's own copy of Claude Code, `~/Library/Application Support/Claude/claude-code/
    /// <version>/claude`, as the 2026-09-30 bug hunt recorded it. Not verified on this Mac: Claude Desktop is not
    /// installed here. What is verified (Claude Code 2.1.287's binary) is that Claude Code knows it is started by Claude
    /// Desktop, as the entrypoint `claude-desktop`. The kernel's argv needs no list; only this fallback, used for a
    /// process libproc may not read, does — and a guess here would turn `less /…/claude` into a session.
    static func psExecutable(_ args: String) -> String {
        let first = firstToken(args)
        let folder = " Support/Claude/claude-code/"
        guard first.hasSuffix("/Library/Application"), args.dropFirst(first.count).hasPrefix(folder) else { return String(first) }
        // `<version>/claude`, then the end of the line or a space: one version folder, no further path, no space inside.
        let rest = args.dropFirst(first.count + folder.count)
        guard let slash = rest.firstIndex(of: "/"), rest.startIndex < slash, !rest[..<slash].contains(" ") else { return String(first) }
        let name = rest[rest.index(after: slash)...]
        guard name == "claude" || name.hasPrefix("claude ") else { return String(first) }
        return String(args[..<name.index(name.startIndex, offsetBy: "claude".count)])
    }

    /// The most pids `ps -p` is asked about in one go. An agent tree is sixteen rows here and the argument
    /// limit is far above this, but a list is built from whatever the last full pass found, and a machine
    /// running dozens of agents should fall back to the one call that is guaranteed to be a single fork.
    static let maxPidsPerQuery = 256

    static func psRows(query: PSQuery = .all, selectionLimit: Int = maxPidsPerQuery) -> [PSRow] {
        var args = ["-axo", "pid=,ppid=,pcpu=,rss=,etime=,args="]
        if case .pids(let pids) = query {
            // No tree to ask about is a legitimate answer, not a reason to list the machine: the last full
            // pass found no agent running, and a light pass cannot discover one — that is what the full pass
            // every ten seconds is for.
            guard !pids.isEmpty else { return [] }
            // Privileged fallback queries can cover many system processes. Even 4,096 Int32 PIDs use
            // less than 45 KB of argument space; keep larger selections on the full-table fallback.
            if pids.count <= min(selectionLimit, 4_096) {
                args = ["-o", "pid=,ppid=,pcpu=,rss=,etime=,args=", "-p", pids.map(String.init).joined(separator: ",")]
            }
        }
        // `ps -p` exits non-zero when every pid it was given has gone. Returning no rows is correct in that
        // case and also prevents a failed command's partial table from producing false orphan candidates.
        //
        // A UTF-8 locale, stated. An app opened from Finder or the Dock has no `LANG`, and in the C locale `ps`
        // rewrites every byte above 127: `/Users/x/项目/server.js` came back as `/Users/x/M-iM-!M-9M-gM^[M-./…`,
        // so no configured server under a non-ASCII path was ever matched to its process, labelled in the live
        // tree, or offered as an orphan to quit. `en_US` also fixes the decimal point `parsePS` reads.
        //
        // Killed at the timeout or output limit, `ps` has printed part of the table, and a part is not a smaller machine: a child
        // printed before its parent reads as parentless, so a live agent's server would be listed as an orphan
        // with a Quit button. No rows is the answer that cannot be mistaken for one.
        guard let result = try? Shell.runSync("/bin/ps", args, cwd: nil, env: psEnvironment(ProcessInfo.processInfo.environment), timeout: 5, stdin: nil) else { return [] }
        return parsePS(result)
    }

    static func parsePS(_ result: ShellResult) -> [PSRow] {
        guard result.succeeded else { return [] }
        return parsePS(result.stdoutString)
    }

    /// `base` with a UTF-8 locale stated, which is what `ps` is run with.
    static func psEnvironment(_ base: [String: String]) -> [String: String] {
        var env = base
        env["LC_ALL"] = "en_US.UTF-8"
        return env
    }

    /// Rows of `pid=,ppid=,pcpu=,rss=,etime=,args=`.
    ///
    /// `ps` prints `%cpu` in the locale's own decimal separator: started from a shell with `LANG=de_DE.UTF-8`
    /// every row read `0,0`, failed `Double`, and was dropped — no agents, no orphans, and every Quit refused as
    /// "process has already exited".
    static func parsePS(_ output: String) -> [PSRow] {
        var out: [PSRow] = []
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
            guard parts.count >= 6, let pid = Int32(parts[0]), let ppid = Int32(parts[1]),
                  let cpu = Double(parts[2]) ?? Double(parts[2].replacingOccurrences(of: ",", with: ".")), let rss = Int64(parts[3]) else { continue }
            out.append(PSRow(pid: pid, ppid: ppid, cpu: cpu, rss: rss, elapsed: parseElapsed(String(parts[4])), args: String(parts[5])))
        }
        return out
    }

    /// `[[dd-]hh:]mm:ss`
    static func parseElapsed(_ s: String) -> TimeInterval {
        var days = 0.0
        var rest = s
        if let dash = s.firstIndex(of: "-") { days = Double(s[..<dash]) ?? 0; rest = String(s[s.index(after: dash)...]) }
        let parts = rest.split(separator: ":").compactMap { Double($0) }
        var secs = 0.0
        for p in parts { secs = secs * 60 + p }
        return days * 86400 + secs
    }
}

/// Watches agent config folders with FSEvents and coalesces changes. Noisy runtime folders (transcripts, logs,
/// caches) are ignored so a running session does not trigger rescans.
final class DirectoryWatcher: @unchecked Sendable {
    struct Change: Sendable, Equatable {
        var onlyClaudeStateFile: Bool
        var onlyBookkeepingFiles: Bool
        var containsClaudeStateFile: Bool
        var triggerNames: Set<String>

        init(paths: [String], claudeStateFile: URL, claudeHome: URL? = nil, codexHome: URL? = nil) {
            let spellings = Set([claudeStateFile.path, claudeStateFile.resolvingSymlinksInPath().path])
            onlyClaudeStateFile = !paths.isEmpty && paths.allSatisfy { spellings.contains($0) }
            containsClaudeStateFile = paths.contains { spellings.contains($0) }
            let home = claudeHome ?? claudeStateFile.deletingLastPathComponent()
            onlyBookkeepingFiles = !paths.isEmpty && paths.allSatisfy { path in
                spellings.contains(path) || Self.isClaudeBookkeeping(path, home: home)
                    || (codexHome.map { Self.isCodexManagedUpdate(path, home: $0) } ?? false)
            }
            triggerNames = Set(paths.map { URL(fileURLWithPath: $0).lastPathComponent })
        }

        /// Measured plugin bookkeeping, not a general lock/temp exclusion. Actual marketplace,
        /// settings and skill edits remain immediate even when they arrive in the same burst.
        static func isClaudeBookkeeping(_ path: String, home: URL) -> Bool {
            let roots = [home.path, home.resolvingSymlinksInPath().path]
            guard let root = roots.first(where: { path.hasPrefix($0 + "/") }) else { return false }
            let parts = path.dropFirst(root.count + 1).split(separator: "/").map(String.init)
            if parts.count == 2, parts[0] == "plugins",
               ["known_marketplaces.json.lock", "known_marketplaces_claudeai.json.lock"].contains(parts[1]) { return true }
            if parts.count == 2, parts[0] == "plugins",
               parts[1].range(of: #"^plugin-directory-cache-v\d+\.json(?:\.lock|\.tmp\.[0-9a-f]+)?$"#,
                              options: .regularExpression) != nil { return true }
            if parts.count == 4, ["skills", "plugins"].contains(parts[0]), parts[1] == "synced",
               parts[3] == ".last-complete-round" { return true }
            if parts.count >= 4, ["skills", "plugins"].contains(parts[0]), parts[1] == "synced",
               parts[3] == ".staging" || parts[3].hasPrefix(".replaced-") { return true }
            if parts.count == 4, parts[0] == "skills", parts[1] == "synced",
               parts[3] == "manifest.json" { return true }
            if parts.count == 4, parts[0] == "plugins", parts[1] == "synced",
               parts[3].range(of: #"^\.marketplaces\.json(?:\.tmp\.[0-9a-f]+)?$"#,
                              options: .regularExpression) != nil { return true }
            guard parts.count == 3, parts[0] == "plugins", parts[1] == "store" else { return false }
            // Every built-in plugin's state, not only agents-md's: Claude Code 2.1.331 rewrites the same 20 bytes of
            // `cc-plugin-diff_builtin-<hash>.json` whenever a session edits a file, and each rewrite started a full scan.
            // On 2026-12-13 it started 74 of 92 scans in 92 minutes, and Herdway was scanning 32 % of that time (its
            // `Scan` log). Nothing reads this folder.
            return parts[2].range(of: #"^cc-plugin-[a-z0-9-]+_builtin-[0-9a-f]+\.json(?:\.lock|\.tmp\.[0-9a-f]+)?$"#,
                                  options: .regularExpression) != nil
        }

        /// Codex rematerializes built-ins and extracts remote bundles into a reserved staging
        /// tree while agents work. These updates refresh within five minutes; user/project skills,
        /// custom plugins and configuration still scan immediately, as does manual Refresh.
        static func isCodexManagedUpdate(_ path: String, home: URL) -> Bool {
            let path = URL(fileURLWithPath: path).standardizedFileURL.path
            let roots = [home, home.resolvingSymlinksInPath()].flatMap { home in
                ["skills/.system", "plugins/.remote-plugin-install-staging", "plugins/.plugin-appserver"].map {
                    home.appending(path: $0).standardizedFileURL.path
                }
            }
            return roots.contains { path == $0 || path.hasPrefix($0 + "/") }
        }

        mutating func merge(_ other: Change) {
            onlyClaudeStateFile = onlyClaudeStateFile && other.onlyClaudeStateFile
            onlyBookkeepingFiles = onlyBookkeepingFiles && other.onlyBookkeepingFiles
            containsClaudeStateFile = containsClaudeStateFile || other.containsClaudeStateFile
            triggerNames.formUnion(other.triggerNames)
        }
    }

    private struct TargetSnapshot: Equatable {
        var exists: Bool
        var isDirectory: Bool
        var inode: UInt64
        var size: Int64
        var mtimeSec: Int
        var mtimeNsec: Int
        var watchParent: String?

        static func capture(path: String) -> TargetSnapshot {
            var st = stat()
            let parent = DirectoryWatcher.nearestExistingDirectory(to: URL(fileURLWithPath: path).deletingLastPathComponent())?.path
            guard stat(path, &st) == 0 else {
                return TargetSnapshot(exists: false, isDirectory: false, inode: 0, size: 0, mtimeSec: 0, mtimeNsec: 0, watchParent: parent)
            }
            return TargetSnapshot(
                exists: true,
                isDirectory: (st.st_mode & S_IFMT) == S_IFDIR,
                inode: UInt64(st.st_ino),
                size: st.st_size,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec,
                watchParent: parent
            )
        }
    }

    private var stream: FSEventStreamRef?
    private var kqueueSources: [DispatchSourceFileSystemObject] = []
    private var nonRecursiveSnapshots: [String: TargetSnapshot] = [:]
    private let onChange: @Sendable (Change) -> Void
    private let claudeStateFile: URL
    private let claudeHome: URL
    private let codexHome: URL
    private var pendingChange: Change?
    private var burstDeadline: DispatchTime?
    private var pendingWork: DispatchWorkItem?
    private let queue = DispatchQueue(label: "herdway.watcher")
    private static let onQueue = DispatchSpecificKey<Bool>()
    /// What this watcher was asked for, as given. A scan asks again each time, and an unchanged answer keeps the
    /// watcher it has: see `covers`.
    private let requestedPaths: Set<String>
    private let requestedContent: Set<String>
    private struct Scope: Equatable {
        var complete: Bool
        var content: [String]
        var directories: [String]
        var files: Set<String>
        var linked: [String]
        var streamRoots: [String]
        var nonRecursiveTargets: [String]
    }
    private let scope: Scope
    /// The directories we were actually asked to watch. Standalone files and not-yet-created paths live in
    /// `nonRecursiveTargets` (watched via non-recursive kqueue) so their parent — notably `$HOME` — is never
    /// subscribed recursively in FSEvents.
    private var watchedContentDirectories: [String] { scope.content }
    private var watchedDirectories: [String] { scope.directories }
    private var watchedFiles: Set<String> { scope.files }
    /// Where a symlinked folder an agent reads from — `skills`, `agents`, one skill — actually lives. FSEvents
    /// follows no link inside a watched tree and reports a watched link by its target, so a dotfiles layout
    /// (`~/.claude -> ~/dotfiles/claude`, `~/.claude/skills -> …`) produced events nothing matched, or no events
    /// at all, and no edit there ever rescanned. Every change under one of these is relevant.
    private var linkedDirectories: [String] { scope.linked }
    /// Exposed for regression tests verifying `$HOME` is never subscribed recursively in FSEvents.
    var watchedStreamRoots: [String] { scope.streamRoots }

    private final class FSEventCallbackBox: @unchecked Sendable {
        var handler: (([(path: String, flags: FSEventStreamEventFlags)]) -> Void)?
        var stopped = false
    }

    private var fsCallbackBox: FSEventCallbackBox?

    private static let interesting = ["skills", "agents", "commands", "plugins", "rules", "prompts", "extensions", "hooks", "skills-cursor", "skill", "workflows", "global_workflows"]
    private static let interestingFiles = ["settings.json", "settings.local.json", "config.toml", "hooks.json", "mcp.json", "mcp-config.json", "mcp_config.json", "opencode.jsonc", "opencode.json", ".claude.json", ".codex-global-state.json", "CLAUDE.md", "AGENTS.md", "GEMINI.md", ".mcp.json"]

    convenience init(paths: [String], contentDirectories: [String] = [], onChange: @escaping @Sendable () -> Void) {
        self.init(paths: paths, contentDirectories: contentDirectories, claudeStateFile: ClaudeConfig.defaultStateFile,
                  onBurst: { _ in onChange() })
    }

    init(paths: [String], contentDirectories: [String] = [], claudeStateFile: URL, claudeHome: URL? = nil, codexHome: URL? = nil,
         onBurst: @escaping @Sendable (Change) -> Void) {
        self.onChange = onBurst
        self.claudeStateFile = claudeStateFile
        self.claudeHome = claudeHome ?? AgentKind.claude.homeDirectory
        self.codexHome = codexHome ?? AgentKind.codex.homeDirectory
        requestedPaths = Set(paths)
        requestedContent = Set(contentDirectories)
        queue.setSpecific(key: Self.onQueue, value: true)
        scope = Self.watchScope(paths: paths, contentDirectories: contentDirectories)
        if !scope.streamRoots.isEmpty {
            let box = FSEventCallbackBox()
            box.handler = { [weak self] events in self?.handleFSEvents(events) }
            fsCallbackBox = box
            let retainBox: CFAllocatorRetainCallBack = { ptr in
                guard let ptr else { return nil }
                _ = Unmanaged<FSEventCallbackBox>.fromOpaque(ptr).retain()
                return ptr
            }
            let releaseBox: CFAllocatorReleaseCallBack = { ptr in
                guard let ptr else { return }
                Unmanaged<FSEventCallbackBox>.fromOpaque(ptr).release()
            }
            var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
                                               retain: retainBox, release: releaseBox, copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
                guard let info else { return }
                let box = Unmanaged<FSEventCallbackBox>.fromOpaque(info).takeUnretainedValue()
                guard !box.stopped else { return }
                let cPaths = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
                let n = min(count, cPaths.count)
                var events: [(path: String, flags: FSEventStreamEventFlags)] = []
                events.reserveCapacity(n)
                for i in 0..<n {
                    events.append((cPaths[i], flags[i]))
                }
                box.handler?(events)
            }
            if let s = FSEventStreamCreate(nil, callback, &context, scope.streamRoots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 2.0,
                                           FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)) {
                stream = s
                FSEventStreamSetDispatchQueue(s, queue)
                FSEventStreamStart(s)
            }
        }
        if !scope.nonRecursiveTargets.isEmpty {
            queue.sync {
                for target in scope.nonRecursiveTargets {
                    nonRecursiveSnapshots[target] = TargetSnapshot.capture(path: target)
                }
                installKqueueSources()
            }
        }
    }

    /// Logical paths alone cannot identify an FSEvents subscription: retargeting a configuration or
    /// skill link leaves the old stream watching its former physical directory. Capture the same
    /// resolved scope for construction and reuse, off the main actor at both call sites.
    private static func watchScope(paths: [String], contentDirectories: [String]) -> Scope {
        var complete = true
        let content = Set(contentDirectories.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }).sorted()
        let present = paths.filter { FS.exists(URL(fileURLWithPath: $0)) }
        // A first-run state file or an agent installed after Herdway starts is absent here. Keep its
        // requested scope and watch its existing parent non-recursively via kqueue so creation still
        // triggers a scan without recursively subscribing `$HOME` to FSEvents.
        let presentSet = Set(present)
        let missing = paths.filter { !presentSet.contains($0) }
        let resolved = { (p: String) in URL(fileURLWithPath: p).resolvingSymlinksInPath().path }
        let existingDirectories = present.filter { FS.isDirectory(URL(fileURLWithPath: $0)) }
        let directories = existingDirectories + missing
        let files = present.filter { !FS.isDirectory(URL(fileURLWithPath: $0)) }
        var linked: Set<String> = []
        for dir in existingDirectories.map(resolved) {
            for name in Self.interesting {
                let folder = URL(fileURLWithPath: dir).appending(path: name)
                guard FS.isDirectory(folder) else { continue }
                if FS.isSymlink(folder) { linked.insert(resolved(folder.path)) }
                guard let entries = GuardedIO.listDirectory(folder, includeHidden: true).urls else {
                    complete = false
                    continue
                }
                for entry in entries where FS.isSymlink(entry) && FS.isDirectory(entry) {
                    linked.insert(resolved(entry.path))
                }
            }
        }
        // Only genuinely watched existing directories and symlink targets enter recursive FSEvents.
        // Standalone files (like `~/.claude.json`) and missing agent homes (like `~/.copilot`) are
        // monitored non-recursively via kqueue so `$HOME` is never recursively subscribed.
        let streamRoots = Set(existingDirectories.map(resolved) + linked).sorted()
        let isCoveredByStream: (String) -> Bool = { path in
            let canonical = resolved(path)
            return streamRoots.contains { root in
                canonical == root || canonical.hasPrefix(root + "/")
            }
        }
        let nonRecursive = Set((files + missing).filter { !isCoveredByStream($0) }).sorted()
        return Scope(complete: complete, content: content, directories: Set(directories + directories.map(resolved)).sorted(),
                     files: Set(files + files.map(resolved)), linked: linked.sorted(), streamRoots: streamRoots,
                     nonRecursiveTargets: nonRecursive)
    }

    private func installKqueueSources() {
        var watchDirs: Set<String> = []
        var watchFiles: Set<String> = []
        for target in scope.nonRecursiveTargets {
            let snap = nonRecursiveSnapshots[target] ?? TargetSnapshot.capture(path: target)
            if let parent = snap.watchParent { watchDirs.insert(parent) }
            if snap.exists && !snap.isDirectory {
                watchFiles.insert(target)
            }
        }
        for dir in watchDirs.sorted() {
            addKqueueSource(path: dir, events: [.write, .rename, .delete, .revoke])
        }
        for file in watchFiles.sorted() {
            addKqueueSource(path: file, events: [.write, .extend, .rename, .delete, .attrib, .revoke])
        }
    }

    private func addKqueueSource(path: String, events: DispatchSource.FileSystemEvent) {
        let fd = open(path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events, queue: queue)
        source.setEventHandler { [weak self] in
            self?.reconcileNonRecursiveTargets()
        }
        source.setCancelHandler {
            close(fd)
        }
        kqueueSources.append(source)
        source.resume()
    }

    private func cancelKqueueSources() {
        for source in kqueueSources { source.cancel() }
        kqueueSources.removeAll(keepingCapacity: false)
    }

    private func reconcileNonRecursiveTargets() {
        var changed: [String] = []
        var needsReinstall = false
        for target in scope.nonRecursiveTargets {
            let previous = nonRecursiveSnapshots[target]
            let current = TargetSnapshot.capture(path: target)
            if previous != current {
                nonRecursiveSnapshots[target] = current
                if previous?.exists != current.exists || current.exists {
                    changed.append(target)
                }
                if previous?.exists != current.exists || previous?.inode != current.inode || previous?.watchParent != current.watchParent {
                    needsReinstall = true
                }
            }
        }
        if needsReinstall {
            cancelKqueueSources()
            installKqueueSources()
        }
        if !changed.isEmpty {
            handle(changed)
        }
    }

    /// True when a watcher for this request would watch what this one already does. Replacing a watcher is not
    /// free: the new stream starts "since now", so a change the old one had seen and was still debouncing belonged
    /// to neither.
    func covers(paths: [String], contentDirectories: [String]) -> Bool {
        guard requestedPaths == Set(paths), requestedContent == Set(contentDirectories) else { return false }
        let current = Self.watchScope(paths: paths, contentDirectories: contentDirectories)
        // A spent scan budget or failed listing says nothing about existing linked watches. Keep
        // the known subscription until a complete read can decide whether it needs replacing.
        return !current.complete || scope == current
    }

    /// FSEvents accepts existing directories only. The ancestor is the stream's scope; `isRelevant`
    /// still limits incoming events to the paths the caller requested, including when none exists yet.
    static func nearestExistingDirectory(to url: URL) -> URL? {
        var current = url
        while !FS.isDirectory(current) {
            let parent = current.deletingLastPathComponent()
            guard parent.path != current.path else { return nil }
            current = parent
        }
        return current
    }

    /// The watched root `path` is judged under: the deepest one that holds it. Two can — `~/.gemini/config` and
    /// `~/.gemini/config/config.json`, asked for before Antigravity had written it, which a missing path is watched as —
    /// and `first(where:)` over a list made from a `Set` took either, in an order Swift seeds per launch: under the
    /// folder, `config.json` is no file of interest, and in about half of all launches its creation rescanned nothing.
    static func root(of path: String, among roots: [String]) -> String? {
        roots.filter { path == $0 || path.hasPrefix($0 + "/") }.max { $0.count < $1.count }
    }

    /// True when a changed path is one Herdway actually watches for. Exposed for tests.
    func isRelevant(_ paths: [String]) -> Bool {
        paths.contains { p in
            if watchedContentDirectories.contains(where: { root in
                p == root || (URL(fileURLWithPath: p).deletingLastPathComponent().path == root && p.hasSuffix(".md"))
            }) { return true }
            if watchedFiles.contains(p) { return true }
            if linkedDirectories.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) { return !p.contains("/node_modules/") }
            // Events under a parent we only watch for one file's sake (the home folder) are not ours.
            guard let root = Self.root(of: p, among: watchedDirectories) else { return false }
            // Creation, replacement or removal of the root itself changes the inventory too.
            if p == root { return true }
            // Only components BELOW the watched root describe agent configuration. An agent home placed
            // under a folder named `skills` or `agents` used to make every log/transcript write relevant.
            let relative = p.dropFirst(root.count)
            let comps = relative.split(separator: "/")
            if comps.count == 1, let name = comps.first,
               name == CodexProjectAssociations.settingsDatabaseName || name == CodexProjectAssociations.settingsDatabaseName + "-wal" { return true }
            if comps.contains("node_modules") { return false }
            if comps.starts(with: ["plugins", "cache"]), comps.count > 2 { return false }
            // What a session writes: Claude Code's transcripts and Workflow runs (`projects/<p>/<session>/workflows/…`,
            // `…/subagents/workflows/…`), Cursor's agent transcripts. A `workflows` folder there is a run, not a
            // configuration, and matched below it rescanned everything on every write while the run went on.
            if comps.first == "projects" {
                // Antigravity stores its project registry directly here as projects/<id>.json.
                // Registry changes affect discovery; deeper session and workflow writes stay idle.
                return comps.count == 1 || (comps.count == 2 && comps.last?.hasSuffix(".json") == true)
            }
            if let last = comps.last, Self.interestingFiles.contains(String(last)) { return true }
            // ~/.claude/skills/x/SKILL.md → "skills" is a component after the agent home
            return comps.contains { part in Self.interesting.contains(where: { $0 == part }) }
        }
    }

    /// Classifies raw FSEvents path/flag pairs, filtering administrative events and bare root-directory
    /// metadata bumps while throttling drop/rescan notices onto the bookkeeping cadence. Exposed for tests.
    func classifyFSEvents(_ events: [(path: String, flags: FSEventStreamEventFlags)]) -> Change? {
        let ignoredFlags = FSEventStreamEventFlags(
            kFSEventStreamEventFlagHistoryDone
            | kFSEventStreamEventFlagEventIdsWrapped
            | kFSEventStreamEventFlagMount
            | kFSEventStreamEventFlagUnmount
        )
        let rescanFlags = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped
        )
        let structuralFlags = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated
            | kFSEventStreamEventFlagItemRemoved
            | kFSEventStreamEventFlagItemRenamed
            | kFSEventStreamEventFlagRootChanged
        )
        var concrete: [String] = []
        var rescanOnly: [String] = []
        for (path, flags) in events {
            if (flags & ignoredFlags) != 0 { continue }
            guard isRelevant([path]) else { continue }
            if (flags & rescanFlags) != 0 {
                rescanOnly.append(path)
                continue
            }
            // Ignore bare metadata-only directory bumps on a watched root itself (e.g. macOS touching
            // `~/.claude` mtime when an ignored file inside it changes). Structural changes (create/remove/
            // rename/root-changed) on the root still trigger immediately.
            let isDirEvent = (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)) != 0
            if isDirEvent, (flags & structuralFlags) == 0,
               !watchedContentDirectories.contains(path),
               !watchedFiles.contains(path),
               watchedDirectories.contains(path) || linkedDirectories.contains(path) {
                continue
            }
            concrete.append(path)
        }
        var combined: Change?
        if !concrete.isEmpty {
            combined = Change(paths: concrete, claudeStateFile: claudeStateFile, claudeHome: claudeHome, codexHome: codexHome)
        }
        if !rescanOnly.isEmpty {
            var rescanChange = Change(paths: rescanOnly, claudeStateFile: claudeStateFile, claudeHome: claudeHome, codexHome: codexHome)
            rescanChange.onlyBookkeepingFiles = true
            rescanChange.onlyClaudeStateFile = false
            if combined == nil { combined = rescanChange } else { combined?.merge(rescanChange) }
        }
        return combined
    }

    private func handleFSEvents(_ events: [(path: String, flags: FSEventStreamEventFlags)]) {
        guard let change = classifyFSEvents(events) else { return }
        enqueueChange(change)
    }

    private func handle(_ paths: [String]) {
        let relevant = paths.filter { isRelevant([$0]) }
        guard !relevant.isEmpty else { return }
        let change = Change(paths: relevant, claudeStateFile: claudeStateFile, claudeHome: claudeHome, codexHome: codexHome)
        enqueueChange(change)
    }

    private func enqueueChange(_ change: Change) {
        if pendingChange == nil { pendingChange = change } else { pendingChange?.merge(change) }
        guard let burst = pendingChange else { return }
        // Set the upper bound on the first event. A busy agent may never leave a three-second
        // quiet interval, even when a genuine settings edit is waiting in the same burst.
        let now = DispatchTime.now()
        let deadline = burstDeadline ?? (now + 10)
        burstDeadline = deadline
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self, onChange] in
            self?.burstDeadline = nil
            self?.pendingChange = nil
            self?.pendingWork = nil
            onChange(burst)
        }
        pendingWork = work
        if now >= deadline { work.perform() }
        else { queue.asyncAfter(deadline: min(now + 3, deadline), execute: work) }
    }

    #if DEBUG
    /// Fixture synchronization with an actual FSEvent, rather than assuming when macOS delivers it.
    var hasPendingChange: Bool { queue.sync { pendingWork != nil } }
    #endif

    deinit {
        // A change already seen and still being debounced is delivered, not cancelled: the work item holds only
        // `onChange`, and the watcher that replaces this one starts "since now" and will never be told of it.
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
        }
        let box = fsCallbackBox
        // Callbacks run on `queue` (FSEvents via retained box + weak self; kqueue via weak self). Drain any
        // in-flight callback, disarm the FSEvents box, and cancel all kqueue sources before storage goes.
        let stopOnQueue = {
            box?.stopped = true
            box?.handler = nil
            self.cancelKqueueSources()
        }
        if DispatchQueue.getSpecific(key: Self.onQueue) == true {
            stopOnQueue()
        } else {
            queue.sync { stopOnQueue() }
        }
        if let s = stream {
            FSEventStreamRelease(s)
        }
    }
}
