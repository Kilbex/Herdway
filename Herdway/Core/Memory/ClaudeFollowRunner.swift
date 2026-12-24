import Foundation
import MemoPierKit

protocol ClaudeFollowClient: Sendable {
    func followingProjects() async throws -> [ManagedProject]
    func syncClaude(project: String) async throws -> MemoryJSON
}
extension ProjectMemoryClient: ClaudeFollowClient {}

actor ClaudeFollowRunner {
    static let shared = ClaudeFollowRunner()
    enum Trigger: Sendable { case launch, rescan, noteChange }
    struct Result: Sendable { var report: MemoryJSON?; var error: String? }
    private var lastAttempt: [String: Date] = [:]
    private var observer: (@Sendable () async -> Void)?
    private var running = false
    private var pending: (client: any ClaudeFollowClient, trigger: Trigger, now: Date)?
    private var deferred: Task<Void, Never>?
    private var results: [String: Result] = [:]
    deinit { deferred?.cancel() }
    func result(project: String) -> Result? { results[project] }
    static func isDue(now: Date, lastAttempt: Date?, lastSync: Double?, newest: Double?, trigger: Trigger) -> Bool {
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < 60 { return false }
        if trigger == .noteChange, let lastSync, let newest, newest <= lastSync { return false }
        return true
    }
    private static func newestNote(in folders: [String]) -> TimeInterval? {
        var newest: TimeInterval?
        for folder in folders {
            let url = URL(fileURLWithPath: folder)
            // Directory mtime advances on unlink, rename, or moving an older `.md` file in,
            // which file mtimes alone miss while another older note remains.
            if let dirValues = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
               let dirTime = dirValues.contentModificationDate?.timeIntervalSince1970 {
                newest = max(newest ?? dirTime, dirTime)
            }
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.contentModificationDateKey]
            ) else { continue }
            for file in files where file.pathExtension == "md" && file.lastPathComponent != "MEMORY.md" {
                guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
                      let time = values.contentModificationDate?.timeIntervalSince1970 else { continue }
                newest = max(newest ?? time, time)
            }
        }
        return newest
    }
    func run(client: any ClaudeFollowClient = ProjectMemoryClient(), trigger: Trigger, now: Date = Date(), onChange: (@Sendable () async -> Void)? = nil) async {
        if let onChange { observer = onChange }
        if running {
            // Preserve a broader `.launch`/`.rescan` trigger if a narrower `.noteChange` arrives behind it.
            let nextTrigger: Trigger = (pending?.trigger != nil && pending?.trigger != .noteChange && trigger == .noteChange) ? pending!.trigger : trigger
            pending = (client, nextTrigger, now)
            return
        }
        running = true
        var attempted = false
        var shortestDelay: TimeInterval?
        let projects = (try? await client.followingProjects()) ?? []
        for project in projects.sorted(by: { $0.id < $1.id }) {
            guard !Task.isCancelled, project.enabled else { continue }
            let newest = Self.newestNote(in: project.claudeFollow?.folders ?? [])
            guard Self.isDue(now: now, lastAttempt: lastAttempt[project.id], lastSync: project.claudeFollow?.lastSync, newest: newest, trigger: trigger) else {
                let hasPendingChange = newest.map { $0 > (project.claudeFollow?.lastSync ?? 0) } ?? (trigger == .noteChange)
                if let attempt = lastAttempt[project.id], now.timeIntervalSince(attempt) < 60, hasPendingChange {
                    let delay = max(0.1, 60 - now.timeIntervalSince(attempt))
                    shortestDelay = shortestDelay.map { min($0, delay) } ?? delay
                }
                continue
            }
            attempted = true
            lastAttempt[project.id] = now
            do { results[project.id] = Result(report: try await client.syncClaude(project: project.id), error: nil) }
            catch { results[project.id] = Result(report: nil, error: error.localizedDescription) }
        }
        if let delay = shortestDelay, deferred == nil {
            deferred = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                await self?.retryPendingChange(client: client)
            }
        }
        if attempted { await observer?() }
        running = false
        if let queued = pending {
            pending = nil
            await run(client: queued.client, trigger: queued.trigger, now: max(queued.now, Date()))
        }
    }
    private func retryPendingChange(client: any ClaudeFollowClient) async {
        deferred = nil
        await run(client: client, trigger: .noteChange)
    }
    static func summary(_ report: MemoryJSON, since: Double?) -> String {
        func count(_ key: String) -> Int { Int(report["counts"]?[key]?.number ?? 0) }
        let date = since.map { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .omitted) }
        return "\(count("new")) Claude \(count("new") == 1 ? "note" : "notes") added, \(count("revised")) updated" + (date.map { " since " + $0 } ?? "")
            + (count("kept_local") > 0 ? ". \(count("kept_local")) kept as you edited \(count("kept_local") == 1 ? "it" : "them") — see Review." : ".")
    }
}
