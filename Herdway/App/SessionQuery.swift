import Foundation

/// The current Sessions list, owned by AppModel for this launch only. Returning to the screen never
/// restarts a transcript search; that explicit read remains owned by the screen's search controller.
struct SessionQuery: Equatable, Sendable {
    struct ExactList: Equatable, Sendable {
        var ids: Set<String>
        var label: String
        var includeDescendants = true
    }

    var search = ""
    var agent: AgentKind?
    var project: SessionProjectScope = .all
    var chip: SessionChip?
    var day: Date?
    var hideChildRuns = true
    var showEmpty = false
    var exact: ExactList?
    var sortOrder = [KeyPathComparator(\SessionRecord.startedAt, order: .reverse)]
    var source: String?

    enum Condition: String, CaseIterable, Identifiable {
        case search, agent, project, chip, day, spawned, empty, exact
        var id: String { rawValue }
    }

    func conditions(calendar: Calendar = .current) -> [(condition: Condition, label: String)] {
        var result: [(Condition, String)] = []
        if !search.isEmpty { result.append((.search, "Text: “\(search)”")) }
        if let agent { result.append((.agent, "Agent: \(agent.displayName)")) }
        if project != .all { result.append((.project, "Project: \(project.label)")) }
        if let chip { result.append((.chip, chip.title)) }
        if let day { result.append((.day, "Day: \(ActivityCalendarCopy.shortDay(day, calendar: calendar))")) }
        if hideChildRuns { result.append((.spawned, "Spawned runs hidden")) }
        if !showEmpty { result.append((.empty, "Empty runs hidden")) }
        if let exact { result.append((.exact, exact.label)) }
        return result
    }

    mutating func clear(_ condition: Condition) {
        switch condition {
        case .search: search = ""
        case .agent: agent = nil
        case .project: project = .all
        case .chip: chip = nil
        case .day: day = nil
        case .spawned: hideChildRuns = false
        case .empty: showEmpty = true
        case .exact: exact = nil
        }
    }

    /// The origin stays visible while the person refines the preset, but the conditions always describe
    /// the current list. In particular, clearing a project cannot leave its old name in this strip.
    var routeLabel: String? {
        guard let source else { return nil }
        let labels = conditions().filter { $0.condition != .spawned && $0.condition != .empty }.map(\.label)
        return "From \(source)" + (labels.isEmpty ? "" : ": " + labels.joined(separator: " · "))
    }
}
