import SwiftUI

extension FindingDisposition {
    var tint: Color {
        switch self {
        case .changes: HerdwayTheme.accentText
        case .review: .caution
        case .information: .info
        }
    }
}

struct FindingDispositionBadge: View {
    let disposition: FindingDisposition
    var body: some View {
        Label(disposition.title, systemImage: disposition.symbol)
            .font(.caption2).foregroundStyle(disposition.tint)
    }
}

/// What Herdway can change, what it helps investigate, and what it cannot do — in one place, because the Doctor's
/// "What Herdway can solve" sheet and the Help guide say it and must not say it differently.
struct HerdwayLimit: Identifiable, Sendable {
    enum Kind: Sendable { case changes, investigate, limits, coverage, records }
    let kind: Kind
    let title: String
    let symbol: String
    let text: String
    var id: String { title }

    var tint: Color {
        switch kind {
        case .changes: HerdwayTheme.accentText
        case .investigate: .caution
        case .limits: .info
        case .coverage, .records: .secondary
        }
    }
}

enum HerdwayLimits {
    static let all: [HerdwayLimit] = [
        HerdwayLimit(kind: .changes, title: "Changes Herdway can make", symbol: "slider.horizontal.3",
                    text: "Use supported switches for skills, plugins and MCP servers; adjust supported settings; move selected files to the Trash; stop selected processes. Each action remains your choice. Config writes have backups and an Undo path."),
        HerdwayLimit(kind: .investigate, title: "Problems Herdway helps you investigate", symbol: "magnifyingglass",
                    text: "Find broken setup paths, inspect conflicting instructions, measure MCP startup, and trace recorded context growth. A warning is a reason to inspect. Disabling a component changes availability; it does not repair that component."),
        HerdwayLimit(kind: .limits, title: "Limits Herdway cannot remove", symbol: "info.circle",
                    text: "Provider outages, rate limits and model response time stay with the provider. Herdway cannot guarantee correct AI output, eliminate prompt injection, decide which context is necessary, or reconstruct deleted history. Local quota readings may be stale; usage attribution is a proxy."),
        HerdwayLimit(kind: .coverage, title: "Coverage depends on the tool", symbol: "doc.text.magnifyingglass",
                    text: "For Antigravity quota, choose Check usage in Herdway’s menu bar or open Antigravity Settings → Usage. Check usage runs agy’s account report. Herdway reads Claude Code and Codex quotas from local caches. Missing records, private formats and agent updates can leave gaps. Measured values describe those records. Estimates are labelled. A scan with no findings does not certify the setup as safe."),
        // RECORD_PLAN L25–L27, one sentence each: what the records behind "why it stopped" and "what it ran" leave out.
        HerdwayLimit(kind: .records, title: "What the agents' records leave out", symbol: "text.magnifyingglass",
                    text: "A lost connection has no recorded cause: the agent's sentence says how the reply broke off, not whose network or service dropped it. No record says whether a turn that ended on an error used quota, so Herdway never links the two. A command's record says what the agent asked to run and, from Claude Code 2.1.294, who allowed it — not what the command did: a listed command is worth a look, not a verdict, and a session with none listed was checked for nothing else."),
        // HANDOFF_PLAN L32–L34, one sentence each: what the record of a changed file, git's answer and a handoff note leave out.
        HerdwayLimit(kind: .records, title: "What a changed file's record leaves out", symbol: "doc.badge.gearshape",
                    text: "A command that wrote a file through a shell, and a tool's own file API, leave no edit record: the Changed list is what the agent's edit tools recorded, and git status shows the tree whoever changed it. Git's answer is the tree as it is now, shared by every session and by you: an uncommitted file may be your own change, a clean one may have been reverted, and a folder that is gone says nothing of who removed it. Cursor's current edit tool records no line count, and a conversation Antigravity stores encrypted is not read for changes. A handoff note is the session's own words; what the next agent makes of it is that agent's, and a session cannot be moved from one agent to another."),
    ]
}

struct HerdwayLimitsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                HerdwayMark(size: 30)
                VStack(alignment: .leading, spacing: 4) {
                    Text("A clearer setup. A decision you control.")
                        .font(.herdwayPageTitle).tracking(-0.5)
                    Text("Herdway reads local evidence, helps you inspect problems, and offers specific changes.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 16)
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Close explanation")
            }
            .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 16)
            .background(HerdwayTheme.surface)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(HerdwayLimits.all) { limit in
                        block(limit.title, symbol: limit.symbol, color: limit.tint, text: limit.text)
                    }
                }
                .padding(20)
            }

            Divider()

            HStack {
                Text("Local evidence · Specific actions · Honest limits")
                    .font(.herdwayMono).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            .background(HerdwayTheme.surface)
        }
        .frame(width: 650, height: 620)
        .background(HerdwayTheme.canvas)
    }

    private func block(_ title: String, symbol: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            IconTile(symbol: symbol, tint: color, size: 30)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.herdwaySectionTitle)
                Text(text).font(.callout).foregroundStyle(.secondary).lineSpacing(2.5)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
    }
}
