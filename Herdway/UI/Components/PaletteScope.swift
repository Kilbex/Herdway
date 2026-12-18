import Foundation

/// Scopes narrow the catalogue before ranking, including when the search field is empty.
enum PaletteScope: String, CaseIterable, Identifiable, Sendable {
    case all, projects, sessions, capabilities, actions

    var id: Self { self }

    var title: String {
        switch self {
        case .all: "Everything"
        case .projects: "Projects"
        case .sessions: "Sessions"
        case .capabilities: "Capabilities"
        case .actions: "Actions"
        }
    }

    var prompt: String {
        switch self {
        case .all: "Search your workspace…"
        case .projects: "Find a project…"
        case .sessions: "Find a conversation…"
        case .capabilities: "Find a skill, server or agent…"
        case .actions: "Find an action or destination…"
        }
    }

    func includes(_ kind: PaletteItem.Kind) -> Bool {
        switch self {
        case .all: true
        case .projects: kind == .project
        case .sessions: kind == .session
        case .capabilities: kind == .skill || kind == .server || kind == .agent
        case .actions: kind == .command || kind == .destination
        }
    }
}
