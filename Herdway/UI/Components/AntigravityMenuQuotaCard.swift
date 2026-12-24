import SwiftUI

struct AntigravityMenuQuotaCard: View {
    @EnvironmentObject private var model: AppModel
    let status: AgentStatus?
    let summary: QuotaAgentSummary?

    private var actionTitle: String {
        if model.antigravityCheck == .checking { return HerdwayL10n.string("Checking…") }
        return HerdwayL10n.string(summary == nil ? "Check usage" : "Refresh usage")
    }

    var body: some View {
        let canCheck = AntigravityQuota.executable(for: status) != nil
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label(AgentKind.antigravity.displayName, systemImage: AgentKind.antigravity.symbol)
                    .font(.callout.weight(.semibold))
                Spacer()
                if canCheck {
                    Button(actionTitle) {
                        Task { await model.checkAntigravityUsage() }
                    }
                    .controlSize(.small)
                    .disabled(model.antigravityCheck == .checking)
                    .accessibilityLabel("Antigravity: \(actionTitle)")
                    .accessibilityHint("Asks agy for your Antigravity account limits")
                    .help("Run agy’s /usage command to check your account limits with Antigravity.")
                }
            }
            if let summary {
                ForEach(summary.readings) { reading in RunwayRow(reading: reading, showsAgent: false) }
                if let checkedAt = summary.primary?.window.fetchedAt {
                    Text("Last checked \(checkedAt.formatted(date: .abbreviated, time: .shortened)) with agy")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if case .failed(let failure) = model.antigravityCheck {
                Text(failure.message).font(.caption).foregroundStyle(.secondary)
            } else if model.antigravityCheck == .noQuota {
                Text("agy reported no quota windows for this account.").font(.caption).foregroundStyle(.secondary)
            } else if !canCheck, status?.isInstalled == true {
                let tally = model.tally(for: .antigravity)
                if tally.usageRecorded > 0 {
                    Text("\(tally.usageText) in indexed sessions").font(.caption)
                }
                Text("See your account limits in Antigravity Settings → Usage. The agy CLI can check them here.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if summary == nil {
                Text("Check usage asks agy for your account’s model-group limits.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(HerdwayTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(HerdwayTheme.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}
