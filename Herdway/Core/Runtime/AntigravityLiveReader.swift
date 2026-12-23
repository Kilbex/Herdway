import Foundation

/// The three hosts mirror each other's summaries. A live row must belong to the matching product,
/// have its own conversation file there, and have a running summary or a current kernel lock holder.
struct AntigravityLiveReader {
    private struct SummaryCache {
        let stamp: String
        let locks: [String]
        let rows: [AntigravitySummary]
        var retrying = false
    }
    private var summaries: [URL: SummaryCache] = [:]
    private struct Context {
        var series: [Int] = []
        var window: Int?
        var model: String?
    }
    private struct CachedContext {
        var stamp: String
        var rows: [(index: Int, reading: AntigravityRequest)]
        var value: Context
    }
    private var contexts: [URL: CachedContext] = [:]
    private let patience = SQLite.Patience(busyTimeoutMs: 8, pauses: [], budget: 0.01, snapshotLimitBytes: 0)

    static func folder(_ process: LiveProcess) -> String? {
        let args = process.arguments ?? process.command.split(separator: " ").map(String.init)
        for (i, arg) in args.enumerated() {
            let value = arg == "--app_data_dir" && i + 1 < args.count ? args[i + 1] :
                arg.hasPrefix("--app_data_dir=") ? String(arg.dropFirst("--app_data_dir=".count)) : ""
            if !value.isEmpty {
                let name = URL(fileURLWithPath: value).lastPathComponent
                if AntigravityLayout.dataFolderNames.contains(name) { return name }
            }
        }
        if URL(fileURLWithPath: process.executable).lastPathComponent == "agy" { return "antigravity-cli" }
        if process.executable.contains("/Antigravity IDE.app/") { return "antigravity-ide" }
        if process.executable.contains("/Antigravity.app/") { return "antigravity" }
        return nil
    }

    mutating func sessions(roots: [URL], processes: [LiveProcess], index: SessionIndex) -> [LiveSession] {
        let hosts = processes.filter { $0.agent == .antigravity && $0.role == .agent }
        guard !hosts.isEmpty && !roots.isEmpty else { summaries.removeAll(); contexts.removeAll(); return [] }
        let active = Set(hosts.compactMap(Self.folder))
        let surfaceRoots = roots.filter { active.contains($0.lastPathComponent) }.map { root in
            let directory = root.appending(path: "presence").path
            // The kernel reports the physical path, including when the user's data folder is a symlink.
            return (root: root, presence: GitLocator.real(directory) ?? directory)
        }
        let lockDirs = Set(surfaceRoots.map(\.presence))
        let held = ProcessMonitor.openFileHolders(among: hosts.map(\.pid)) { path in
            guard path.hasSuffix(".lock") else { return nil }
            let url = URL(fileURLWithPath: path)
            return lockDirs.contains(url.deletingLastPathComponent().path) ? path : nil
        }
        var result: [LiveSession] = [], retained = Set<URL>(), seen = Set<String>()
        for (root, presence) in surfaceRoots {
            let db = root.appending(path: "conversation_summaries.db")
            guard FS.exists(db) else { continue }
            let wal = URL(fileURLWithPath: db.path + "-wal")
            if FS.fileSize(db) == 0 && FS.fileSize(wal) == 0 {
                summaries.removeValue(forKey: root)
                continue
            }
            let stamp = AntigravityConversations.stamp(db)
            let locks = held.keys.compactMap { path -> String? in
                let url = URL(fileURLWithPath: path)
                return url.deletingLastPathComponent().path == presence ? url.deletingPathExtension().lastPathComponent : nil
            }.sorted()
            if summaries[root]?.stamp != stamp || summaries[root]?.locks != locks || summaries[root]?.retrying == true {
                switch AntigravitySummaries.read(db, liveLockIDs: locks, patience: patience) {
                case .success(let rows):
                    summaries[root] = SummaryCache(stamp: stamp, locks: locks, rows: rows)
                case .failure(let failure) where failure.isBusy && summaries[root]?.retrying == false:
                    // Keep one sample through a writer's lock. Check again on the next poll even if its stamp is unchanged.
                    summaries[root]?.retrying = true
                case .failure:
                    summaries.removeValue(forKey: root)
                    continue
                }
            }
            let folder = root.lastPathComponent
            let servers = hosts.filter { Self.folder($0) == folder && URL(fileURLWithPath: $0.executable).lastPathComponent.hasPrefix("language_server") }
            for s in summaries[root]?.rows ?? [] {
                guard !s.killed, !s.id.isEmpty, !s.id.contains("/"), s.id != ".", s.id != "..",
                      s.dataFolder.isEmpty || URL(fileURLWithPath: s.dataFolder).lastPathComponent == folder else { continue }
                let pid = held[presence + "/" + s.id + ".lock"]
                let working = s.status == "CASCADE_RUN_STATUS_RUNNING" || s.notFullyIdle
                guard working || (pid != nil && s.status == "CASCADE_RUN_STATUS_IDLE") else { continue }
                let database = root.appending(path: "conversations/\(s.id).db")
                let file: URL
                if FS.exists(database) {
                    file = database
                } else {
                    file = database.deletingPathExtension().appendingPathExtension("pb")
                    guard FS.exists(file) else { continue }
                }
                guard seen.insert(s.id).inserted else { continue }
                let record = index.record(id: "antigravity|" + s.id)
                let context: Context
                if file == database {
                    context = readContext(database)
                    retained.insert(database)
                } else {
                    context = Context()
                }
                let currentEnd: TurnEnding? = {
                    guard let end = record?.lastTurnEnding else { return nil }
                    if let inputAt = s.lastUserInput {
                        guard let endAt = end.at, endAt.timeIntervalSince(inputAt) >= -1 else { return nil }
                    }
                    return end
                }()
                var item = LiveSession(agent: .antigravity, sessionId: s.id, pid: pid ?? (servers.count == 1 ? servers[0].pid : nil),
                    name: s.name ?? record?.title.nonEmpty ?? "Antigravity", cwd: record?.projectPath.nonEmpty ?? (s.workspaces.count == 1 ? s.workspaces[0] : ""),
                    projectAssociation: record?.projectAssociation, status: s.status, startedAt: record?.startedAt, version: nil,
                    transcriptPath: file.path, contextTokens: context.series.last, contextWindow: context.window,
                    usage: nil, costEstimate: nil, lastActivity: s.lastModified, model: context.model, isProcessAlive: true)
                item.agentSurface = AntigravityConversations.productLabel(folder)
                item.parentSessionId = s.parentId.nonEmpty
                item.contextSeries = context.series
                item.contextSeriesFromTail = context.series.count == ProcessMonitor.liveSeriesLimit
                let ranFor = s.lastModified.flatMap { end in s.lastUserInput.map { max(0, end.timeIntervalSince($0)) } }
                let liveProblem = !working ? currentEnd.flatMap {
                    ($0.kind == .finished || $0.kind == .stoppedByYou) ? nil : TurnEnding.liveCode(for: $0)
                } : nil
                item.turn = LiveTurn(finished: !working && currentEnd?.kind == .finished ? true : nil,
                    phase: working ? .working : .ready, since: working ? s.lastUserInput : s.lastModified,
                    ranFor: working ? nil : ranFor, interrupted: !working && currentEnd?.kind == .stoppedByYou,
                    problem: liveProblem)
                result.append(item)
            }
        }
        contexts = contexts.filter { retained.contains($0.key) }
        return result.sorted { $0.id < $1.id }
    }

    private mutating func readContext(_ file: URL) -> Context {
        let stamp = AntigravityConversations.stamp(file)
        if let old = contexts[file], old.stamp == stamp { return old.value }
        let old = contexts[file]
        guard case .success(let head) = SQLite.read(path: file.path, sql: "SELECT MAX(idx) AS last FROM gen_metadata", patience: patience) else {
            return old?.value ?? Context()
        }
        let latest = head.first?["last"] as? Int
        let previous = old?.rows.last?.index
        let keep = latest.flatMap { last in previous.map { $0 <= last && last - $0 < ProcessMonitor.liveSeriesLimit } } == true
        guard case .success(let rows) = AntigravityRequest.read(file.path, tail: ProcessMonitor.liveSeriesLimit, since: keep ? previous : nil, patience: patience) else {
            return old?.value ?? Context()
        }
        var readings = keep ? (old?.rows.dropLast().map { $0 } ?? []) : []
        readings += rows.reversed().compactMap { row in
            guard let i = row["idx"] as? Int, let item = row["request"] as? AntigravityRequest else { return nil }
            return (i, item)
        }
        readings = Array(readings.suffix(ProcessMonitor.liveSeriesLimit))
        var value = Context()
        for (_, reading) in readings {
            value.model = reading.model ?? value.model
            value.window = reading.window ?? value.window
            if let context = reading.context { value.series.append(context) }
        }
        contexts[file] = CachedContext(stamp: stamp, rows: readings, value: value)
        return value
    }
}
