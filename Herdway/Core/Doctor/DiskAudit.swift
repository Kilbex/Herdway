import Foundation

/// Sizes of the agents' data folders, with the entries that are known to grow without bound.
struct DiskEntry: Identifiable, Codable, Hashable, Sendable {
    var id: String { path }
    var agent: AgentKind
    var path: String
    var bytes: Int64
    var files: Int
    var truncated: Bool
    var category: String        // "Transcripts", "Logs", "Caches", "Config", "Plugins", "Other"
    var reclaimable: Bool       // safe to delete when the agent is not running
    var note: String?
}

struct DiskReport: Codable, Sendable {
    var entries: [DiskEntry] = []
    var perAgent: [AgentKind: Int64] = [:]
    var computedAt: Date?
    /// Free space on the volume the home folder is on, or nil when macOS did not say. A finding about a file's
    /// size is ranked against this: 653 MB is a quarter of a percent of 244 GB and a tenth of 6 GB.
    var freeBytes: Int64?
    var reclaimableBytes: Int64 { entries.filter(\.reclaimable).reduce(0) { $0 + $1.bytes } }
    func entries(for agent: AgentKind) -> [DiskEntry] { entries.filter { $0.agent == agent }.sorted { $0.bytes > $1.bytes } }
}

actor DiskAudit {
    private var cache: DiskReport?
    private var cachedAt: Date?

    func run(force: Bool = false) async -> DiskReport {
        if !force, let cache, let cachedAt, Date().timeIntervalSince(cachedAt) < 600 { return cache }
        let report = await Task.detached(priority: .utility) { Self.compute() }.value
        cache = report; cachedAt = Date()
        return report
    }

    /// Known folders per agent. Anything else at the top level is measured as "Other".
    private static let known: [AgentKind: [(String, String, Bool, String?)]] = [
        .claude: [
                        // Retention is spelled out by the Doctor finding, which knows the configured cleanupPeriodDays.
            ("projects", "Transcripts", false, "Session transcripts and auto-memory."),
            ("file-history", "Caches", true, "Snapshots used by /rewind. Safe to trash when no session is running."),
            ("paste-cache", "Caches", true, "Pasted text/images from prompts."),
            ("shell-snapshots", "Caches", true, "Shell environment snapshots; regenerated on launch."),
            ("session-env", "Caches", true, "Per-session environment files."),
            ("debug", "Logs", true, "Debug logs."),
            ("telemetry", "Logs", true, "Failed telemetry events waiting for retry."),
            ("tasks", "Caches", true, "Background task outputs."),
            ("downloads", "Caches", true, nil), ("cache", "Caches", true, nil), ("backups", "Caches", true, "Settings backups written by Claude Code."),
            ("plugins", "Plugins", false, "Installed plugins and their node_modules."), ("skills", "Config", false, nil), ("agents", "Config", false, nil), ("commands", "Config", false, nil),
            ("history.jsonl", "Logs", false, "Prompt history for the input box."), ("stats-cache.json", "Caches", true, nil),
        ],
        .codex: [
            ("sessions", "Transcripts", false, "Rollout files, one per thread. Codex never deletes them."),
            // Archived rollouts still back threads in Codex's index. Trashing the folder
            // leaves those threads pointing to missing history, just like deleting an active rollout.
            ("archived_sessions", "Transcripts", false, "Archived conversation history, still referenced by Codex's thread index."),
            ("logs_2.sqlite", "Logs", true, "Debug log database. Known to grow by GB; delete with all Codex processes closed (openai/codex#22444)."),
            ("logs_2.sqlite-wal", "Logs", true, "Write-ahead log of the debug database; grows ~5 MB/s while streaming."),
            ("logs_2.sqlite-shm", "Logs", true, nil),
            ("thread_history_1.sqlite", "Transcripts", false, "Thread history database used by the desktop app."),
            ("thread_history_1.sqlite-wal", "Transcripts", false, nil),
            ("state_5.sqlite", "Config", false, "Thread index; Herdway reads it read-only."),
            // Not reclaimable as a folder. It was listed as "older database generations, safe to trash", and the
            // Doctor offered to move all of it to the Trash — but on this Mac it also holds `codex-dev.db`, which
            // the ChatGPT app keeps open (automations, inbox items, the thread catalog; its WAL written that
            // hour), beside the June copies of logs_2 and state_5 the label described.
            ("sqlite", "Config", false, "Databases the Codex desktop app keeps open (codex-dev.db: automations, inbox, thread catalog), beside older copies of logs_2 and state_5. Not safe to trash as a folder."),
            (".tmp", "Caches", true, "Temporary files, bundled marketplaces."),
            ("shell_snapshots", "Caches", true, nil), ("cache", "Caches", true, nil), ("tmp", "Caches", true, nil),
            ("generated_images", "Caches", false, "Images produced by imagegen."), ("attachments", "Caches", false, nil), ("visualizations", "Caches", true, nil),
            ("plugins", "Plugins", false, "Plugin cache incl. app-server binaries (hundreds of MB)."), ("skills", "Config", false, nil),
            ("computer-use", "Plugins", false, "Computer-use helper app."), ("memories", "Config", false, nil), ("history.jsonl", "Logs", false, nil), ("log", "Logs", true, nil),
            ("thread-writer-locks", "Caches", false, "Lock files for running threads."), ("ambient-suggestions", "Caches", true, nil),
        ],
        // `worktrees` is not a cache: each folder in it is a git worktree Cursor made for a background agent,
        // registered in its repository's `.git/worktrees` (four here, in two repositories), and may hold work
        // that was never committed. Moved to the Trash, the work goes with it and the repository keeps a record
        // pointing at nothing.
        .cursor: [("extensions", "Plugins", false, "VS Code-style extensions."), ("projects", "Caches", false, nil), ("skills-cursor", "Config", false, nil),
                  ("globalStorage", "Transcripts", false, "Cursor's local desktop conversation records and global app state. Delete conversations in Cursor."),
                  ("workspaceStorage", "Transcripts", false, "Cursor's workspace state and local desktop conversation history. Delete conversations in Cursor."),
                  ("worktrees", "Other", false, "Git worktrees Cursor created for background agents, each registered in its repository and possibly holding uncommitted work. Remove one with `git worktree remove`, not the Trash."),
                  ("ai-tracking", "Logs", true, nil)],
        // The config root (`~/.gemini/config`) and each product's data folder (`antigravity`, `antigravity-cli`,
        // `antigravity-ide`) are walked as roots, so one table names what any of them holds.
        .antigravity: [
            ("conversations", "Transcripts", false, "One file per conversation: SQLite, or encrypted `.pb` for older ones. Delete conversations in Antigravity, which also drops them from its index."),
            ("conversation_summaries.db", "Transcripts", false, "Antigravity's index of its conversations."),
            ("brain", "Transcripts", false, "Each conversation's artifacts, screenshots and recordings, and its plain-text transcript."),
            ("history.jsonl", "Logs", false, "Prompt history for agy's input box."),
            ("crashes", "Logs", true, "Crash reports."), ("log", "Logs", true, "agy's logs."),
            ("cache", "Caches", true, "Regenerable product cache."), ("cli.log", "Logs", true, "Command-line diagnostic log."),
            ("scratch", "Transcripts", false, "Scratch workspaces."), ("html_artifacts", "Transcripts", false, "Saved artifacts."),
            ("persistent_terminals", "Transcripts", false, "Terminal records."), ("sidecar_data", "Plugins", false, "Sidecar state."),
            ("plugin_data", "Plugins", false, "Plugin state."), ("updater", "Config", false, "Update state."), ("daemon", "Config", false, "Service state."),
            ("bin", "Plugins", false, "Helper binaries Antigravity installs and replaces on update."), ("builtin", "Plugins", false, "Skills bundled with Antigravity; it rewrites them."),
            ("plugins", "Plugins", false, nil), ("skills", "Config", false, nil), ("projects", "Config", false, "Antigravity's registered projects."),
            ("global_workflows", "Config", false, nil), ("workflows", "Config", false, nil), ("knowledge", "Config", false, "Knowledge items Antigravity keeps across conversations."),
        ],
        .opencode: [
            ("node_modules", "Plugins", false, nil),
            // ~/.local/share/opencode (the data directory, walked as a root alongside the config home).
            ("log", "Logs", true, "Debug logs."), ("opencode.db", "Transcripts", false, "Session database."),
            ("opencode.db-wal", "Transcripts", false, nil), ("opencode.db-shm", "Transcripts", false, nil),
            ("storage", "Transcripts", false, nil), ("snapshot", "Caches", true, "File snapshots for undo."),
            ("repos", "Caches", true, nil), ("bin", "Plugins", false, nil),
        ],
        .copilot: [("logs", "Logs", true, nil), ("session-state", "Transcripts", false, nil), ("session-store.db", "Transcripts", false, nil)],
    ]

    /// Folders measured as one entry each, beside an agent's roots. Antigravity's browser profile and its backup sit in
    /// `~/.gemini` next to its other folders; walked as roots they would list Chrome's profile files one by one.
    private static var wholeFolders: [AgentKind: [(URL, String, Bool, String?)]] { [
        .antigravity: [
            (AntigravityLayout.geminiFolder.appending(path: "antigravity-browser-profile"), "Caches", false,
             "The browser profile Antigravity's browser agent uses, with its sign-ins."),
            (AntigravityLayout.geminiFolder.appending(path: "antigravity-backup"), "Caches", true, "A backup Antigravity made of its own folder."),
        ],
    ] }

    /// How a known top-level item of an agent's folder is filed, or nil for one the table does not name.
    /// `reclaimable` is what puts a "Move to Trash" button on a Doctor card.
    static func classification(agent: AgentKind, name: String) -> (category: String, reclaimable: Bool, note: String?)? {
        guard let k = (known[agent] ?? []).first(where: { $0.0 == name }) else { return nil }
        return (k.1, k.2, k.3)
    }

    /// How a reclaimable size ranks against the disk it sits on.
    ///
    /// High when it would matter to the volume — at least 5 % of what is free, or a disk already under
    /// 10 GB — Medium when it is merely large. Before this the debug-log finding was High above 200 MB with
    /// no reference to the disk, and led the Doctor on a machine with 244 GB free, ahead of an 801-line
    /// CLAUDE.md paid for on every session start. Round 6's own rule was that low disk severity must not
    /// outrank a broken setup; this is the arithmetic that rule needed.
    static func severity(reclaimable bytes: Int64, free: Int64?) -> FindingSeverity {
        guard let free, free >= 0 else { return .medium }
        if free < 10_000_000_000 { return .high }
        return Double(bytes) / Double(free) >= 0.05 ? .high : .medium
    }

    /// The plain available capacity — what `df` prints — not the "important usage" figure, which adds the
    /// space macOS could purge and read 456 GB here against `df`'s 244. The smaller number is the one a
    /// finding about disk pressure should be measured against.
    static func freeBytes(at url: URL = FS.home) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Measures the item a Trash action would move. A link to a cache holds only the link's bytes:
    /// its target stays where it is, so neither the disk total nor reclaimable space may include it.
    static func entry(for url: URL, agent: AgentKind, category: String, reclaimable: Bool, note: String?) -> DiskEntry {
        let link = FS.isSymlink(url)
        let stats = link ? (bytes: FS.fileSize(url), files: 1, truncated: false)
                         : FS.directoryStats(url, maxEntries: 80_000)
        return DiskEntry(agent: agent, path: url.path, bytes: stats.bytes, files: stats.files,
                         truncated: stats.truncated, category: category,
                         reclaimable: reclaimable && !link,
                         note: link ? "Symbolic link; its target stays in place when the link is moved to the Trash." : note)
    }

    static func compute() -> DiskReport {
        var report = DiskReport()
        report.freeBytes = freeBytes()
        for agent in AgentKind.allCases {
            var roots = [agent.homeDirectory] + agent.dataDirectories
            if agent == .claude {
                let stateFile = ClaudeConfig.defaultStateFile
                let homePrefix = agent.homeDirectory.standardizedFileURL.path
                let statePath = stateFile.standardizedFileURL.path
                if statePath != homePrefix && !statePath.hasPrefix(homePrefix + "/") {
                    roots.append(stateFile)
                }
            }
            var total: Int64 = 0
            for root in roots where FS.exists(root) {
                if !FS.isDirectory(root) {
                    let b = FS.fileSize(root); total += b
                    report.entries.append(DiskEntry(agent: agent, path: root.path, bytes: b, files: 1, truncated: false, category: "Config", reclaimable: false, note: nil))
                    continue
                }
                for child in FS.children(of: root, includeHidden: true) {
                    let name = child.lastPathComponent
                    if name == ".DS_Store" { continue }
                    let known = classification(agent: agent, name: name)
                    let isDB = name.hasSuffix(".sqlite") || name.hasSuffix(".db") || name.hasSuffix("-wal")
                    let item = entry(for: child, agent: agent, category: known?.category ?? (isDB ? "Logs" : "Other"),
                                     reclaimable: known?.reclaimable ?? false, note: known?.note)
                    total += item.bytes
                    if known != nil || item.bytes > 1_000_000 || FS.isDirectory(child) {
                        report.entries.append(item)
                    }
                }
            }
            for (folder, category, reclaimable, note) in wholeFolders[agent] ?? [] where FS.isDirectory(folder) {
                let item = entry(for: folder, agent: agent, category: category, reclaimable: reclaimable, note: note)
                total += item.bytes
                report.entries.append(item)
            }
            report.perAgent[agent] = total
        }
        report.computedAt = Date()
        return report
    }
}
