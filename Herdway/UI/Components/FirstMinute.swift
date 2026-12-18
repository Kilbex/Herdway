import SwiftUI

// MARK: - A scan you can watch

/// The first scan as four steps that tick over, from the phases the scan already reports (EXPERIENCE_PLAN T72).
///
/// Shown only while a scan runs with nothing cached to show first — the first launch, or the first launch of a new
/// build — because that is when the Overview would otherwise be a page of dashes for twenty seconds. Every line is a
/// phase's own state and a count the scan has already published; nothing here is estimated.
struct ScanChecklist: View {
    @EnvironmentObject private var model: AppModel

    struct Step: Identifiable, Equatable {
        enum Status: Equatable { case done, running, waiting }
        let id: String
        let status: Status
        let text: String
    }

    /// The steps, from what the phases report. Pure, so each wording can be asserted without a window.
    nonisolated static func steps(phases: [ScanPhase: PhaseProgress], quotaWindows: Int, sessions: Int, projects: Int,
                      agents: [AgentKind], findings: String) -> [Step] {
        func status(_ group: [ScanPhase]) -> Step.Status {
            let states = group.map { phases[$0]?.state ?? .pending }
            if states.allSatisfy({ if case .done = $0 { return true }; if case .skipped = $0 { return true }; return false }) { return .done }
            return states.contains { $0 != .pending } ? .running : .waiting
        }
        // `git` belongs to the step it runs in: it follows `usage`, and a Sessions step that ticked and then went back
        // to a spinner while it ran would say the index was not done when it was.
        let setup: [ScanPhase] = [.inventory, .disk, .usage, .git, .forecast, .settings]
        let runningSetup = setup.first { phases[$0]?.state == .running }
        let quota = status([.quota]), sessionState = status([.permissions, .sessions]), setupState = status(setup), doctor = status([.runtime, .doctor])
        let progress = phases[.sessions]?.detail ?? ""
        return [
            Step(id: "quota", status: quota,
                 text: quota == .done ? (quotaWindows > 0 ? "Read \(Format.count(quotaWindows, "quota window"))" : "No quota readings on this Mac")
                    : ScanCopy.scanning(.quota)),
            Step(id: "sessions", status: sessionState,
                 text: sessionState == .done ? (sessions > 0 ? "\(Format.count(sessions, "session")) in \(Format.count(projects, "project"))" : "No sessions on this Mac yet")
                    : sessionState == .running && !progress.isEmpty ? progress : ScanCopy.scanning(.sessions)),
            Step(id: "setup", status: setupState,
                 text: setupState == .done ? (agents.isEmpty ? "No agent setup found" : "Found \(Format.list(agents.map(\.displayName)))")
                    : ScanCopy.scanning(runningSetup ?? .inventory)),
            Step(id: "doctor", status: doctor,
                 text: doctor == .done ? findings : "Checking your setup…"),
        ]
    }

    /// Counted as Projects will list them: no spawned runs, no session with no folder, one spelling per folder. A
    /// Codex record with no cwd made "2 projects" of one, so the checklist said "3 sessions in 3 projects" beside a
    /// Projects list of one.
    nonisolated static func projectCount(_ sessions: [SessionRecord]) -> Int {
        Set(sessions.filter { !$0.isChild }.compactMap(\.associatedProjectPath)).count
    }

    static let newBuildNote = "This is a new build of Herdway, so it reads every session once more to be sure its numbers are its own. The next launch starts from where this one ends."

    var body: some View {
        let steps = Self.steps(phases: model.phases, quotaWindows: model.quota.windows.count,
                               sessions: model.sessions.sessions.filter { !$0.isChild }.count,
                               projects: Self.projectCount(model.sessions.sessions),
                               agents: model.inventory.agents.filter(\.homeExists).map(\.kind),
                               findings: model.findingSummary)
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Reading your agents' records…").font(.herdwaySectionTitle)
                ForEach(steps) { step in
                    HStack(spacing: 10) {
                        Group {
                            switch step.status {
                            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(HerdwayTheme.accentText)
                            case .running: ProgressView().controlSize(.small)
                            case .waiting: Image(systemName: "circle").foregroundStyle(.tertiary)
                            }
                        }
                        .frame(width: 18)
                        Text(step.text).font(.callout)
                            .foregroundStyle(step.status == .waiting ? Color.secondary : Color.primary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            .contentTransition(.opacity)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(step.text)
                    .accessibilityValue(step.status == .done ? "done" : step.status == .running ? "in progress" : "waiting")
                }
                if model.coldStart == .newBuild {
                    Text(Self.newBuildNote).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("You can explore Herdway while this finishes. Large histories take longer on the first scan.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
    }
}

// MARK: - A Mac with nothing to read yet

/// What an empty home sees instead of a blank page: each agent Herdway reads and what it unlocks, and a way to
/// look again once one has run.
struct SupportedAgentsCard: View {
    @EnvironmentObject private var model: AppModel

    /// What each agent gives Herdway to show, from the capability flags the readers declare.
    nonisolated static func unlocks(_ agent: AgentKind) -> String {
        var parts: [String] = []
        if agent.sessionsReadable { parts.append("sessions") }
        if agent.cachesQuotaLocally || agent == .antigravity { parts.append("quota") }
        parts.append("setup")
        let text = Format.list(parts)
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("What Herdway will show").font(.herdwaySectionTitle)
                    Text(OverviewEmptyCopy.verdict(installed: []))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button {
                    Task { await model.refreshAll(reason: .manual) }
                } label: {
                    Label("Check again", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isScanBusy)
            }
            BalancedGrid(minimumItemWidth: 230, spacing: 10) {
                ForEach(AgentKind.allCases) { agent in
                    HStack(spacing: 10) {
                        IconTile(symbol: agent.symbol, tint: agent.tileTint, size: 28)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(agent.displayName).font(.callout.weight(.semibold))
                            Text(Self.unlocks(agent)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .herdwayWell(radius: Metrics.tileRadius, padding: 0)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
    }
}
