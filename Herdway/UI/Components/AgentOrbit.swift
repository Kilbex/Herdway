import SwiftUI

/// Direct links to the agents behind the overview. Focus and hover use the same descriptive label.
struct AgentOrbit: View {
    @EnvironmentObject private var model: AppModel
    let agents: [AgentKind]
    @State private var showingSuite = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(agents.prefix(6)) { agent in
                Button {
                    model.agentRequest = agent
                    model.navigate(to: NavDestination(section: .agents, agentsTab: .installed))
                } label: {
                    AgentMonogram(agent: agent, size: 24)
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .help("Explore \(agent.displayName)")
                .accessibilityLabel("Explore \(agent.displayName)")
            }
            Button { showingSuite = true } label: {
                Image(systemName: "square.grid.2x2")
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .accessibilityLabel("Herdway Suite")
            .help("Herdway, MCPTare, QuotaPier and MemoPier")
        }
        .fixedSize()
        .buttonStyle(NavigationRowButtonStyle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Your agents")
        .sheet(isPresented: $showingSuite) { SuiteShowcaseSheet() }
    }
}
