import SwiftUI

/// Opening a conversation is distinct from starting a process. The existing resume controls own validation.
struct FeaturedRecentSession: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord
    var projectScope: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: inspect) {
                HStack(alignment: .top, spacing: 10) {
                    AgentMonogram(agent: session.agent, size: 32)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(session.agent.displayName).fontWeight(.medium)
                            if projectScope == nil {
                                Text("·").accessibilityHidden(true)
                                Text(session.projectLabel).truncationMode(.middle)
                            }
                            Spacer(minLength: 0)
                            if let date = RecentSessions.activityDate(session) {
                                Text(Format.relative(date)).fixedSize()
                            }
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(RecentSessions.title(session))
                                .font(.title3.weight(.semibold))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.up.right")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(HerdwayTheme.accentText)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(NavigationRowButtonStyle())
            .accessibilityLabel("Open \(RecentSessions.title(session)), \(session.agent.displayName), \(session.projectLabel)")
            .help("Open session details")

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) { actions }
            }
        }
        .padding(Metrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var actions: some View {
        SessionResumeButton(session: session, namesSession: true)
        SessionContinueButton(session: session, prominent: true)
    }

    private func inspect() {
        if let projectScope {
            model.openSessions(scope: .folder(projectScope), reveal: session.id)
        } else {
            model.openSession(id: session.id)
        }
    }
}
