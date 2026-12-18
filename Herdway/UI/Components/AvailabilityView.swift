import SwiftUI

/// Transient availability facts lead the Overview; each offers the one useful action in place.
struct AvailabilityView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.noticesAreBlocked {
                row(HerdwayAvailability.blockedNoticesLine, symbol: "bell.slash") {
                    Button("Open Notification Settings", action: SystemNoticeDelivery.openSystemSettings)
                }
            }
            if let interval = model.availability.interval {
                row(interval.line, symbol: "clock.badge.exclamationmark") {
                    if model.loginItemState == .off {
                        Button("Open Herdway at login") {
                            model.setLoginItem(true)
                            if model.loginItemMessage == nil { model.availability.dismissInterval() }
                        }
                    }
                    Button("Dismiss") { model.availability.dismissInterval() }
                }
            }
            if model.availability.autoLoginShown {
                row(HerdwayAvailability.autoLoginLine, symbol: "power") {
                    Button("Undo") { model.setLoginItem(false) }
                    Button("Dismiss") { model.availability.dismissAutoLogin() }
                }
            }
        }
    }
    private func row<Actions: View>(_ line: String, symbol: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: symbol, tint: .caution, size: 28)
            VStack(alignment: .leading, spacing: 8) {
                Text(line).font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10, content: actions).controlSize(.small)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .herdwayCard(radius: Metrics.cardRadius, padding: 14)
    }
}
