import Combine
import Foundation

/// One deliberate history read. Progress stays local to its small view rather than the root model's publisher.
@MainActor
final class SessionDetailController: ObservableObject {
    enum Phase: Sendable, Equatable { case queued, reading, loaded, cancelled, failed }

    struct State: Sendable, Equatable {
        var sessionID: String
        var phase: Phase
        var progress = SessionDetailRead.Progress(bytesRead: 0, totalBytes: 0)
        var message: String? = nil
        var readAt: Date? = nil
        var isBusy: Bool { phase == .queued || phase == .reading }
    }

    @Published var state: State?
    var requestedID: String?
    var generation: UInt64 = 0
    var task: Task<Void, Never>?
    var rebuildGeneration: UInt64 = 0
    var rebuildTask: Task<Void, Never>?

    deinit {
        task?.cancel()
        rebuildTask?.cancel()
    }

    func state(for session: SessionRecord) -> State? {
        guard let state, state.sessionID == session.id else { return nil }
        if state.phase == .loaded, state.readAt != session.detailsReadAt { return nil }
        if session.transcriptFullyParsed, state.phase != .loaded { return nil }
        return state
    }

    static func isEligible(_ session: SessionRecord) -> Bool {
        session.agent == .codex && !session.transcriptFullyParsed && !session.transcriptPath.hasPrefix("db:")
    }
}

extension AppModel {
    /// A repeated press on the same request shares the existing job. A different selection cancels its publication.
    func loadSessionDetails(for session: SessionRecord) {
        guard SessionDetailController.isEligible(session) else { return }
        if sessionDetails.requestedID == session.id { return }
        cancelSessionDetails()
        sessionDetails.requestedID = session.id
        sessionDetails.state = .init(sessionID: session.id, phase: .queued,
                                     progress: .init(bytesRead: 0, totalBytes: UInt64(max(0, session.transcriptBytes))))
        startQueuedSessionDetails()
    }

    func cancelSessionDetails(except selectedID: String? = nil) {
        guard let id = sessionDetails.requestedID, id != selectedID else { return }
        sessionDetails.generation &+= 1
        sessionDetails.task?.cancel()
        sessionDetails.task = nil
        sessionDetails.requestedID = nil
        sessionDetails.state = .init(sessionID: id, phase: .cancelled)
    }

    /// A full refresh owns the dependent usage/forecast work until its last phase, not only its index pass.
    /// Queue this request again so a late scan cannot put older derived values over the accepted details.
    func pauseSessionDetailsForRefresh() {
        sessionDetails.rebuildGeneration &+= 1
        sessionDetails.rebuildTask?.cancel()
        sessionDetails.rebuildTask = nil
        guard let id = sessionDetails.requestedID else {
            sessionDetails.state = nil
            return
        }
        sessionDetails.generation &+= 1
        sessionDetails.task?.cancel()
        sessionDetails.task = nil
        sessionDetails.state = .init(sessionID: id, phase: .queued)
    }

    func startQueuedSessionDetails() {
        guard !isRefreshing, sessionDetails.task == nil, let id = sessionDetails.requestedID else { return }
        guard let session = sessions.record(id: id) else {
            finishSessionDetailFailure(id: id, message: SessionDetailRead.Failure.notAvailable.message)
            return
        }
        if session.transcriptFullyParsed {
            sessionDetails.requestedID = nil
            sessionDetails.state = .init(sessionID: id, phase: .loaded, readAt: session.detailsReadAt ?? session.verifiedAt)
            return
        }
        let generation = sessionDetails.generation
        let previous = sessions
        let indexer = sessionIndexer
        sessionDetails.state = .init(sessionID: id, phase: .reading,
                                     progress: .init(bytesRead: 0, totalBytes: UInt64(max(0, session.transcriptBytes))))
        sessionDetails.task = Task { [weak self] in
            let result = await indexer.loadDetails(for: session, previous: previous) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionDetails.generation == generation,
                          self.sessionDetails.requestedID == id else { return }
                    self.sessionDetails.state = .init(sessionID: id, phase: .reading, progress: progress)
                }
            }
            guard let self, !Task.isCancelled, self.sessionDetails.generation == generation,
                  self.sessionDetails.requestedID == id else { return }
            switch result {
            case .loaded(let index, let revision, let readAt):
                var published = !self.isRefreshing && revision >= self.sessionIndexRevision
                if published { published = await self.publishSessionIndex(index, revision: revision) }
                guard !Task.isCancelled, self.sessionDetails.generation == generation else { return }
                guard published else {
                    // Another publication won — a day roll, a label change, a newer index. The request is still
                    // this one's, and leaving it marked as running kept the spinner up with no job behind it: a
                    // second press was "the same request" and did nothing. Queue it again on the current index.
                    self.sessionDetails.task = nil
                    self.sessionDetails.state = .init(sessionID: id, phase: .queued)
                    self.startQueuedSessionDetails()
                    return
                }
                self.sessionDetails.task = nil
                self.sessionDetails.requestedID = nil
                self.sessionDetails.state = .init(sessionID: id, phase: .loaded, readAt: readAt)
                HerdwayAccessibility.announce("Session details loaded. Recorded changes and ending are available in Details.")
                Snapshotter.note("session-details loaded \(id) records=\(index.sessions.count)")
                await self.runSessionDetailRebuild(revision: revision, selectedID: id)
            case .cancelled:
                self.sessionDetails.task = nil
                self.sessionDetails.requestedID = nil
                self.sessionDetails.state = .init(sessionID: id, phase: .cancelled)
            case .failed(let failure):
                self.finishSessionDetailFailure(id: id, message: failure.message)
            }
        }
    }

    private func finishSessionDetailFailure(id: String, message: String) {
        sessionDetails.task = nil
        sessionDetails.requestedID = nil
        sessionDetails.state = .init(sessionID: id, phase: .failed, message: message)
        HerdwayAccessibility.announce("Session details could not be loaded. " + message)
    }

    func runSessionDetailRebuild(
        revision: UInt64,
        selectedID: String,
        assemble: (@Sendable (SessionIndex, Inventory, Bool) async -> (UsageSignals, Inventory))? = nil
    ) async {
        sessionDetails.rebuildTask?.cancel()
        sessionDetails.rebuildGeneration &+= 1
        let generation = sessionDetails.rebuildGeneration
        let rebuild = Task { [weak self] in
            guard let self else { return }
            if let assemble {
                await self.rebuildAfterSessionDetails(revision: revision, selectedID: selectedID, assemble: assemble)
            } else {
                await self.rebuildAfterSessionDetails(revision: revision, selectedID: selectedID)
            }
        }
        sessionDetails.rebuildTask = rebuild
        await rebuild.value
        if sessionDetails.rebuildGeneration == generation {
            sessionDetails.rebuildTask = nil
        }
    }

    /// Metadata-only enrichment must update every dependent total without running a refresh, an agent or a bench.
    func rebuildAfterSessionDetails(
        revision: UInt64,
        selectedID: String,
        assemble: @escaping @Sendable (SessionIndex, Inventory, Bool) async -> (UsageSignals, Inventory) = { index, existingInventory, includeTemporary in
            await Task.detached(priority: .userInitiated) {
                let signals = UsageAggregator.aggregate(sessions: index, inventory: existingInventory)
                var updated = UsageAggregator.apply(usage: signals, to: existingInventory)
                updated.projects = ProjectAssembler.assemble(inventory: updated, sessions: index, includeTemporary: includeTemporary)
                return (signals, updated)
            }.value
        }
    ) async {
        let scan = scanGeneration
        let invRev = inventoryRevision
        let index = sessions
        let existingInventory = inventory
        let includeTemporary = preferences.includeTemporaryProjects
        let assembled = await assemble(index, existingInventory, includeTemporary)
        guard !Task.isCancelled, !isRefreshing,
              scan == scanGeneration, invRev == inventoryRevision, sessionIndexRevision == revision else { return }
        usage = assembled.0
        inventory = assembled.1
        let updatedInvRev = inventoryRevision
        if let selected = sessions.record(id: selectedID) { await checkGit(for: selected) }
        guard !Task.isCancelled, !isRefreshing,
              scan == scanGeneration, updatedInvRev == inventoryRevision, sessionIndexRevision == revision else { return }
        // This existing path recomputes forecasts, effective switches, findings, verdict and fix outcomes;
        // it does not start the benchmark its name refers to.
        await recomputeAfterBench()
    }
}
