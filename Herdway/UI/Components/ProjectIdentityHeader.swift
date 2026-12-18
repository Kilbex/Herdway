import SwiftUI

/// Keep the folder and its Finder actions in view while switching between activity, memory and setup.
struct ProjectIdentityHeader: View {
    let project: ProjectRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Text(project.name)
                    .font(.herdwayPageTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                    .help(project.displayPath)
                Spacer(minLength: 6)
                RevealInFinderButton(location: .project(project), compact: true)
            }
            PathTrail(location: .project(project)).padding(.leading, -6)
            FlowRow(spacing: 12, rowSpacing: 5) {
                if !project.exists {
                    Label("Folder missing", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.critical)
                }
                if project.isGitRepo {
                    Label("Git repository", systemImage: "arrow.triangle.branch")
                }
                if !project.agents.isEmpty {
                    HStack(spacing: 5) {
                        AgentStack(agents: Array(project.agents.keys))
                        Text(Format.count(project.agents.count, "agent"))
                    }
                }
                if let lastUsed = project.lastUsed {
                    Text("Last active \(Format.relative(lastUsed))")
                        .help(Format.date(lastUsed))
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .contain)
    }
}
