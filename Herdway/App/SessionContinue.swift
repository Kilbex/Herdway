import AppKit
import MemoPierKit
import Observation

struct ContinueRequest: Identifiable {
    let session: SessionRecord
    let target: AgentKind
    let note: String
    let root: String
    var id: String { session.id + target.rawValue + note }
}

enum SessionContinue {
    static func finished(_ session: SessionRecord, input: WorkNoteRunInput) -> Bool {
        guard !input.refreshing.contains(session.id), let current = input.records.first(where: { $0.id == session.id }),
              current.projectPath == session.projectPath,
              current.resumeDirectorySource == session.resumeDirectorySource,
              current.transcriptPath == session.transcriptPath,
              current.lastPromptAt == session.lastPromptAt,
              current.lastTurnEnding == session.lastTurnEnding,
              current.endedAt == session.endedAt else { return false }
        return finished(current, live: input.live)
    }
    static func finished(_ session: SessionRecord, live: [LiveSession]) -> Bool {
        guard MemoryPickups.ordinary(session), let end = session.lastTurnEnding, let at = end.at,
              at <= Date(), Date().timeIntervalSince(at) <= 72 * 3600,
              end.kind == .finished || end.kind == .limit || end.kind.isError,
              (session.lastPromptAt ?? .distantPast) <= at else { return false }
        return !live.contains { item in
            guard item.isProcessAlive, item.agent == session.agent, item.sessionId == session.sessionId else { return false }
            switch item.state { case .working, .waiting: return true; default: return false }
        }
    }
    static func other(_ agent: AgentKind) -> AgentKind { agent == .claude ? .codex : .claude }
    static func direction(_ source: AgentKind, _ target: AgentKind) -> String {
        source == target ? "same_agent" : source.rawValue + "_to_" + target.rawValue
    }
    static func template(source: AgentKind) -> String {
        "Read how the last \(source.displayName) session in this folder ended: call the pickup tool with session \"{session}\". Check it against the files, then carry out what it leaves to do."
    }
    static func clean(_ text: String) throws -> String {
        guard !text.contains("\0") else { throw SessionTerminal.LaunchProblem(reason: "The prompt cannot contain NUL.") }
        let cleaned = String(String.UnicodeScalarView(text.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t"
        }))
        guard cleaned.count <= 2000, !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SessionTerminal.LaunchProblem(reason: "Use a prompt of 1 to 2,000 characters.")
        }
        return cleaned
    }
    static func command(target: AgentKind, prompt: String) throws -> String {
        guard [.claude, .codex, .antigravity].contains(target) else { throw SessionTerminal.LaunchProblem(reason: "This agent has no continuation command.") }
        let prompt = try clean(prompt)
        // A leading dash would be parsed as an agent flag despite shell quoting. A leading space is
        // semantically neutral to the prompt and keeps the entire value a positional argument.
        return (target == .antigravity ? "agy -i " : target.cliName + " ") + Shell.quote(prompt.hasPrefix("-") ? " " + prompt : prompt)
    }
    private static func templateKey(_ source: AgentKind, _ target: AgentKind) -> String {
        "herdway.continue." + source.rawValue + "_to_" + target.rawValue
    }
    static func savedTemplate(source: AgentKind, target: AgentKind, defaults: UserDefaults) -> String {
        defaults.string(forKey: templateKey(source, target)) ?? template(source: source)
    }
    static func save(_ text: String, note: String, source: AgentKind, target: AgentKind, defaults: UserDefaults) throws {
        let value = try clean(text).replacingOccurrences(of: note, with: "{session}")
        defaults.set(value, forKey: templateKey(source, target))
    }
}

/// Visible rows prepare policy and note availability. Native context menus cannot run view tasks.
@MainActor @Observable final class ContinueLocations {
    struct Entry { let note: String?; let root: String }
    private var entries: [String: Entry] = [:]
    @ObservationIgnored private var pending: [String: UUID] = [:]
    @ObservationIgnored private var checked: [String: Date] = [:]
    func entry(_ session: SessionRecord) -> Entry? { entries[session.id] }
    func refused(_ session: SessionRecord) {
        pending[session.id] = nil
        cache(nil, for: session.id)
    }
    func invalidateAll() {
        pending.removeAll(keepingCapacity: true)
        checked.removeAll(keepingCapacity: true)
        entries.removeAll(keepingCapacity: true)
    }
    private func cache(_ entry: Entry?, for id: String) {
        if checked.count >= 256, checked[id] == nil {
            entries.removeAll(keepingCapacity: true)
            checked.removeAll(keepingCapacity: true)
        }
        entries[id] = entry
        checked[id] = Date()
    }
    func check(_ session: SessionRecord, input: WorkNoteRunInput, client: ProjectMemoryClient, force: Bool = false) async {
        let id = session.id
        guard SessionContinue.finished(session, input: input), SessionTerminal.recordedFolderProblem(session) == nil else {
            pending[id] = nil
            checked[id] = nil
            entries[id] = nil
            return
        }
        if !force {
            if pending[id] != nil { return }
            if let at = checked[id], Date().timeIntervalSince(at) < 30 { return }
        }
        let token = UUID()
        pending[id] = token
        let result = await Self.lookup(session, client: client)
        guard pending[id] == token else { return }
        pending[id] = nil
        if !Task.isCancelled { cache(result, for: id) }
    }

    /// Launch reads the current policy and note directly. A row lookup already in flight may
    /// have started before the owner turned notes off or changed this folder's association.
    static func lookup(_ session: SessionRecord, client: ProjectMemoryClient) async -> Entry? {
        let requestedAt = ContinuousClock.now
        guard SessionTerminal.recordedFolderProblem(session) == nil,
              let labels = try? await MemoryLabelsStore.shared.load() else { return nil }
        let eligible = await Task.detached {
            SessionTerminal.directoryProblem(session.projectPath) == nil && WorkNoteRunner.eligible(session, labels: labels)
        }.value
        guard eligible, (try? await client.workNotesEnabled()) == true,
              let targets = try? await client.workNoteTargets(paths: [session.projectPath]),
              let target = targets[session.projectPath],
              await MemoryLabelsStore.shared.exclusionUnchanged(session.id, since: requestedAt), !Task.isCancelled else { return nil }
        let expected = WorkNote.identifier(agent: session.agent.memoryActor, session: session.sessionId)
        let existing = target.notes.array?.first { $0["id"]?.string == expected && ($0["last_record"]?.number ?? 0) >= (session.endedAt?.timeIntervalSince1970 ?? .infinity) }
        if let id = existing?["id"]?.string { return Entry(note: id, root: target.id) }
        // Only an explicit click can flush the writer's quiet period.
        if let end = session.endedAt, Date().timeIntervalSince(end) < 120, end.timeIntervalSince1970 > target.clearedAt {
            return Entry(note: nil, root: target.id)
        }
        return nil
    }
}

extension AppModel {
    func continuationTargetInstalled(_ target: AgentKind) -> Bool { inventory.agentStatus(target)?.cliPath.map { !$0.hasSuffix(".app") } == true }
    func prepareContinuation(_ session: SessionRecord, force: Bool = false) async {
        guard [AgentKind.claude, .codex, .antigravity].contains(where: continuationTargetInstalled) else { return }
        await continueLocations.check(session, input: workNoteInput(), client: projectMemoryClient, force: force)
    }
    func offerContinuation(_ session: SessionRecord, target: AgentKind) {
        _ = startContinuationOffer(session, target: target)
    }
    @discardableResult
    func startContinuationOffer(
        _ session: SessionRecord,
        target: AgentKind,
        ensure: (@Sendable (SessionRecord, WorkNoteRunInput, ProjectMemoryClient) async -> (id: String, root: String)?)? = nil
    ) -> Task<Void, Never>? {
        guard !privacyMode, !quitting, continuationTargetInstalled(target), continueLocations.entry(session) != nil else { return nil }
        continuationProposal &+= 1
        let this = continuationProposal
        let input = workNoteInput(), client = projectMemoryClient
        return Task { [weak self] in
            let note: (id: String, root: String)?
            if let ensure {
                note = await ensure(session, input, client)
            } else {
                note = await WorkNoteRunner.shared.ensureNote(session, input: input, client: client)
            }
            guard let self, this == self.continuationProposal, !self.privacyMode, !self.quitting else { return }
            guard let note else {
                self.continueLocations.refused(session)
                self.noticeRecordID = nil
                self.actionNotice = "This note could not be written."
                return
            }
            self.pendingContinuation = ContinueRequest(session: session, target: target, note: note.id, root: note.root)
        }
    }
    func launchContinuation(_ request: ContinueRequest, prompt: String) async throws {
        guard continuationTargetInstalled(request.target) else { throw SessionTerminal.LaunchProblem(reason: "The target agent command is no longer installed.") }
        let requestedAt = ContinuousClock.now
        guard SessionContinue.finished(request.session, input: workNoteInput()),
              let current = await ContinueLocations.lookup(request.session, client: projectMemoryClient),
              current.note == request.note, current.root == request.root else {
            throw SessionTerminal.LaunchProblem(reason: "This note is no longer available for this session and folder.")
        }
        let command = try SessionContinue.command(target: request.target, prompt: prompt)
        let script = try await Task.detached(priority: .userInitiated) {
            if let reason = SessionTerminal.directoryProblem(request.session.projectPath) { throw SessionTerminal.LaunchProblem(reason: reason) }
            return try SessionTerminal.prepare(projectPath: request.session.projectPath, command: command,
                                               directory: FS.cachesDirectory.appending(path: "Resume"))
        }.value
        // The index and runtime can change while the folder and note are checked.
        // A sheet for an earlier turn must not launch work from a resumed session.
        guard await MemoryLabelsStore.shared.exclusionUnchanged(request.session.id, since: requestedAt),
              !Task.isCancelled, SessionContinue.finished(request.session, input: workNoteInput()) else {
            try? FileManager.default.removeItem(at: script)
            throw SessionTerminal.LaunchProblem(reason: "This session changed. Close this sheet and choose its latest finished turn.")
        }
        do { try await sessionTerminal.open(script) }
        catch { try? FileManager.default.removeItem(at: script); throw error }
        await ContinueActivity.shared.record(root: request.root, source: request.session.agent, target: request.target)
    }
}
