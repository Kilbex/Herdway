import Foundation

/// Scopes narrow the catalogue before ranking, including when the search field is empty.
enum PaletteScope: String, CaseIterable, Identifiable, Sendable {
    case all, projects, sessions, capabilities, actions

    var id: Self { self }

    var title: String {
        switch self {
        case .all: HerdwayL10n.string("Everything")
        case .projects: HerdwayL10n.string("Projects")
        case .sessions: HerdwayL10n.string("Sessions")
        case .capabilities: HerdwayL10n.string("Capabilities")
        case .actions: HerdwayL10n.string("Actions")
        }
    }

    var prompt: String {
        switch self {
        case .all: HerdwayL10n.string("Search your workspace…")
        case .projects: HerdwayL10n.string("Find a project…")
        case .sessions: HerdwayL10n.string("Find a conversation…")
        case .capabilities: HerdwayL10n.string("Find a skill, server or agent…")
        case .actions: HerdwayL10n.string("Find an action or destination…")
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
