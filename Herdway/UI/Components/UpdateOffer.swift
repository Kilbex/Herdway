import SwiftUI

struct UpdateOffer: View {
    @ObservedObject var schedule: UpdateSchedule
    var manualChecker: UpdateChecker? = nil
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if schedule.offerDue {
            VStack(alignment: .leading, spacing: 8) {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Check for new Herdway builds weekly?").font(.herdwaySectionTitle)
                    Text("Ask \(schedule.checker.address.host ?? "the update host") for its release feed once a week. No session data, version, identifier or cookies are sent. Herdway downloads and installs nothing automatically. Change this in Settings → General.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button("Enable Weekly Checks") { schedule.choose(weekly: true) }.buttonStyle(.borderedProminent)
                        Button("Keep Manual Checks") { schedule.choose(weekly: false) }.buttonStyle(.bordered)
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HerdwayTheme.surface)
        } else if let feed = schedule.available {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(HerdwayTheme.accentText)
                    Text("\(feed.label) is available.").font(.callout.weight(.medium))
                    Spacer()
                    Button("View Update…") {
                        Self.prepareUpdatesWindow(from: schedule, into: manualChecker ?? .shared)
                        openWindow(id: HerdwayWindow.updates)
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                }
                .padding(.horizontal, 18).padding(.vertical, 10)
            }
            .background(HerdwayTheme.surface)
        }
    }

    @MainActor
    static func prepareUpdatesWindow(from schedule: UpdateSchedule, into manualChecker: UpdateChecker) {
        if case .updateAvailable = schedule.checker.state, manualChecker.address == schedule.checker.address {
            manualChecker.adopt(schedule.checker.state)
        } else {
            manualChecker.check()
        }
    }
}

struct ReportProblemView: View {
    static let issueURL = URL(string: "https://github.com/Kilbex/Herdway/issues/new/choose")!
    static let discussionsURL = URL(string: "https://github.com/Kilbex/Herdway/discussions")!
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                IconTile(symbol: "exclamationmark.bubble", tint: HerdwayTheme.accentText, size: 32)
                Text("Report a problem").font(.herdwayPageTitle).tracking(-0.4)
            }
            Text("Describe what you expected, what happened, and the steps to reproduce it in Herdway's public issue form.")
                .font(.callout)
            Text("Help → Diagnostic Report shows the build and local scan diagnostics. Read it before copying or attaching it; remove anything you do not want to share. Nothing is sent automatically.")
                .font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("Review Diagnostic Report…") { openWindow(id: HerdwayWindow.diagnosticReport) }
                    .buttonStyle(.bordered)
                Button("Open Public Issue Form…") { openURL(Self.issueURL) }
                    .buttonStyle(.borderedProminent)
            }
            HStack(spacing: 4) {
                Text("Questions and ideas:").font(.callout).foregroundStyle(.secondary)
                Button("Discussions") { openURL(Self.discussionsURL) }
                    .buttonStyle(.inlineLink).font(.callout.weight(.medium))
            }
            Text("The maintainer aims to reply weekly, on a best-effort basis.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24).frame(width: 520).fixedSize(horizontal: false, vertical: true)
        .background(HerdwayTheme.canvas)
    }
}
