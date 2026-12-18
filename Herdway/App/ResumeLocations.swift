import Foundation
import Observation

/// Native menu content has no view task lifecycle. Visible rows prepare a bounded, shared answer before
/// the menu opens. Scoped Observation avoids broadcasting each folder check through the whole workspace.
@MainActor @Observable final class ResumeLocations {
    private struct Entry { var problem: String?; var checked: Date }
    private var entries: [String: Entry] = [:]
    @ObservationIgnored private var pending: [String: Task<String?, Never>] = [:]

    func problem(for session: SessionRecord) -> String? {
        SessionTerminal.sourceProblem(session) ?? entries[session.projectPath]?.problem
    }
    func isReady(_ session: SessionRecord) -> Bool {
        SessionTerminal.sourceProblem(session) == nil && entries[session.projectPath] != nil
            && entries[session.projectPath]?.problem == nil
    }
    func check(_ session: SessionRecord, force: Bool = false) async {
        guard SessionTerminal.sourceProblem(session) == nil else { return }
        let path = session.projectPath
        if !force, let previous = entries[path], Date().timeIntervalSince(previous.checked) < 30 { return }
        if let task = pending[path] { _ = await task.value; return }
        let task = Task.detached(priority: .userInitiated) { SessionTerminal.problem(session) }
        pending[path] = task
        let result = await task.value
        pending[path] = nil
        if entries.count >= 256, entries[path] == nil,
           let oldest = entries.min(by: { $0.value.checked < $1.value.checked })?.key { entries[oldest] = nil }
        entries[path] = Entry(problem: result, checked: Date())
    }
}
