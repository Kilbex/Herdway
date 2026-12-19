import SwiftUI

/// Construct a separate accessible view tree so that tooltips, inspectors and VoiceOver all see the same anonymous data.
struct PrivacyDashboard: View {
    @EnvironmentObject private var model: AppModel
    var compact = false
    @State private var section = "Overview"
    @State private var counts = LocalStatus.Counts([])
    private let sections = ["Overview", "Projects", "Sessions", "Live Runtime"]
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                IconTile(symbol: "eye.slash", tint: HerdwayTheme.accentText, size: compact ? 24 : 28)
                Text("Privacy Mode").font(.herdwaySectionTitle)
                Spacer()
                Button("Turn off") { model.privacyMode = false }
                    .buttonStyle(.bordered).controlSize(.small)
            }
            if !compact {
                Picker("Section", selection: $section) { ForEach(sections, id: \.self) { Text(HerdwayL10n.string($0)).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if section == "Projects" {
                        ForEach(Array(model.inventory.projects.indices), id: \.self) { index in
                            Text("Project \(index + 1)").frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else if section == "Sessions" {
                        ForEach(AgentKind.allCases) { agent in
                            LabeledContent(agent.displayName) {
                                Text(String(model.sessions.sessions.filter { $0.agent == agent }.count))
                                    .font(.herdwayMono)
                            }
                        }
                    } else {
                        LabeledContent("Waiting for you") { Text(String(counts.waiting)).font(.herdwayMono) }
                        LabeledContent("Working") { Text(String(counts.working)).font(.herdwayMono) }
                        LabeledContent("Ready") { Text(String(counts.ready)).font(.herdwayMono) }
                        if section == "Overview" {
                            Divider()
                            ForEach(model.quota.readings(at: model.quotaDisplayDate)) { reading in
                                LabeledContent(reading.window.agent.displayName) {
                                    Text(reading.remainingLabel).font(.herdwayMono)
                                }
                                if let value = reading.remaining {
                                    MeterBar(value: value / 100, tint: HerdwayTheme.accent, height: 5)
                                        .accessibilityLabel("Quota remaining")
                                }
                            }
                        }
                    }
                }
                .padding(14)
                .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
            }
        }
        .padding(compact ? 14 : 20)
        .frame(minWidth: compact ? 320 : 440, minHeight: compact ? 230 : 340)
        .background(HerdwayTheme.canvas)
        .onAppear { counts = LocalStatus.Counts(model.runtime.liveSessions) }
        .onReceive(model.runtimeUpdates) { sample in
            let updated = LocalStatus.Counts(sample.liveSessions)
            if counts != updated { counts = updated }
        }
    }
}
