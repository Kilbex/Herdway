import SwiftUI

/// Replaces Refresh in the toolbar during a scan. The page keeps its own size and the same control is
/// available on every destination, including Overview and pages with a native inspector.
struct ScanStatusButton: View {
    @EnvironmentObject private var model: AppModel
    @State private var showsDetails = false

    var body: some View {
        let completed = ScanProgressRing.landed(model.phases)
        let total = ScanPhase.allCases.count
        let status = ScanCopy.status(model.refreshStatus)
        Button { showsDetails.toggle() } label: {
            Label {
                Text("Scan details")
            } icon: {
                ScanProgressRing()
            }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Scan details")
        .accessibilityValue("\(status), \(completed) of \(total) steps complete")
        .help("\(status) · \(completed) of \(total) steps complete. Show scan details.")
        .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
            ScanProgressDetails()
        }
    }
}

/// The steps are actual completed or skipped phases, not a prediction of remaining time.
struct ScanProgressDetails: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let completed = ScanProgressRing.landed(model.phases)
        let total = ScanPhase.allCases.count
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                HerdwayIllustration(artwork: .inspect, size: 42)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.lastRefresh == nil ? "Gathering your workspace" : "Refreshing your workspace")
                        .font(.herdwaySectionTitle)
                    Text(model.lastRefresh == nil
                         ? "You can keep exploring while your workspace comes together."
                         : "Your current results stay available while Herdway updates them.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(ScanCopy.status(model.refreshStatus))
                    .font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                ProgressView(value: Double(completed), total: Double(total))
                    .tint(HerdwayTheme.accent)
                    .accessibilityLabel("Scan steps complete")
                    .accessibilityValue("\(completed) of \(total)")
                Text("\(completed) of \(total) steps complete · Steps take different amounts of time")
                    .font(.herdwayMono).foregroundStyle(.secondary)
            }

            Divider()
            HStack {
                Eyebrow(text: "Scan steps", tint: .secondary)
                Spacer()
                Text("Scroll to see all \(total)").font(.caption2).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(ScanPhase.allCases) { phase in
                        let progress = model.phases[phase] ?? PhaseProgress()
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: symbol(for: progress.state))
                                .foregroundStyle(tint(for: progress.state))
                                .frame(width: 16).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(phase.label).font(.callout.weight(.medium))
                                Text(progress.detail.isEmpty ? stateLabel(progress.state) : progress.detail)
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(phase.label), \(stateLabel(progress.state))")
                        .accessibilityValue(progress.detail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .contain)
            }
            .frame(maxHeight: 260)
            .scrollIndicators(.visible)
        }
        .padding(18).frame(width: 360)
    }

    private func tint(for state: PhaseProgress.State) -> Color {
        switch state {
        case .done: .positive
        case .running: .caution
        case .skipped: .secondary
        case .pending: .secondary.opacity(0.6)
        }
    }

    private func symbol(for state: PhaseProgress.State) -> String {
        switch state {
        case .done: "checkmark.circle.fill"
        case .running: "circle.inset.filled"
        case .skipped: "minus.circle"
        case .pending: "circle.dotted"
        }
    }

    private func stateLabel(_ state: PhaseProgress.State) -> String {
        switch state {
        case .done: "Complete"
        case .running: "In progress"
        case .skipped: "Skipped"
        case .pending: "Waiting"
        }
    }
}
