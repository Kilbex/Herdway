import SwiftUI

struct MenuBarContentView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettingsAction
    @Environment(\.dismiss) private var dismiss
    @State private var showingCacheInfo = false

    var body: some View {
        // One clock for every quota surface. This panel used to carry its own 30-second `TimelineView`, the
        // Overview's cards carried a second and the status item's title a third, so the same window could be
        // described at three instants up to half a minute apart. `quotaDisplayDate` is the one the model
        // advances, from the runtime sampler it already runs.
        MenuBarDashboard(now: model.quotaDisplayDate, openSection: openSection, openQuota: openQuota,
                         rescan: { Task { await model.refreshAll(reason: .manual) } },
                         showingCacheInfo: $showingCacheInfo,
                         openSettings: openSettings)
            .herdwaySettingsAccess(model)
    }

    private func openSection(_ section: SidebarSection) {
        model.navigate(to: section)
        openWindow(id: HerdwayWindow.main)
        NSApp.activate(ignoringOtherApps: true)
        dismiss()
    }

    private func openQuota() {
        model.navigate(to: .overview, anchor: OverviewVerdict.quotaCardAnchor)
        openWindow(id: HerdwayWindow.main)
        NSApp.activate(ignoringOtherApps: true)
        dismiss()
    }

    private func openSettings() {
        openSettingsAction()
        NSApp.activate(ignoringOtherApps: true)
        dismiss()
    }
}

/// Fixed outer bounds keep an expanded list inside a small display. Only the body scrolls; navigation
/// and refresh stay reachable. A separate view also lets layout tests supply a deterministic clock.
struct MenuBarDashboard: View {
    @EnvironmentObject private var model: AppModel
    let now: Date
    let openSection: (SidebarSection) -> Void
    let openQuota: () -> Void
    let rescan: () -> Void
    @Binding var showingCacheInfo: Bool
    var openSettings: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            if model.noticesAreBlocked {
                Text(HerdwayAvailability.blockedNoticesLine)
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            header
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Two child views rather than one body: the activity block reads `model.runtime`, which is
                    // reassigned every two seconds, and as one body that invalidation redrew all quota cards
                    // at the same cadence.
                    MenuBarActivityBlock(openSection: openSection)
                    MenuBarQuotaBlock(now: now, openQuota: openQuota, openSection: openSection, showingCacheInfo: $showingCacheInfo)
                    if let error = model.lastError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.caution).textSelection(.enabled)
                    }
                }.padding(14)
            }
            // Fill the space between the pinned controls. Content-driven sizing (even with fixedSize) lets
            // scan results and quota expiry resize MenuBarExtra's backing window while it is being presented.
            .frame(maxHeight: .infinity)
            .scrollBounceBehavior(.basedOnSize)
            Divider()
            quickLinks
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            footer
                .fixedSize(horizontal: false, vertical: true)
        }
        // The window must keep the same bounds before opening, during live updates, and when reopened.
        // Overflow belongs to the scroll view, including in the empty/loading states.
        .frame(width: 392, height: 600)
        .background(HerdwayTheme.canvas)
        // A transient menu window must not inherit the workspace's spring/number animations. Keep live
        // updates and pointer feedback in the same backing surface throughout presentation and dismissal.
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }

    private var header: some View {
        let liveStatus = model.isScanBusy ? ScanCopy.status(model.refreshStatus) : model.lastRefreshDescription
        return HStack(spacing: 8) {
            HerdwayMark(size: 22)
            Text("Herdway")
                .font(.system(size: 14, weight: .semibold))
                .tracking(-0.3)
            Spacer(minLength: 6)
            Text(liveStatus)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .help(liveStatus)
                .lineLimit(1)
            if model.isScanBusy {
                ScanStatusButton().labelStyle(.iconOnly).frame(width: 24, height: 24)
            } else {
                Button(action: rescan) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Rescan local data")
                .help("Rescan local data. Agent quota caches update on the agent’s own schedule.")
            }
            Menu {
                Button("Privacy Mode") { model.privacyMode = true }
                Button {
                    triggerSettings()
                } label: {
                    Label("Settings…", systemImage: "gearshape")
                }
                Divider()
                Button("Quit Herdway") { model.quit() }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 24)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("More options")
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(HerdwayTheme.surface)
    }

    private var quickLinks: some View {
        let today = model.dailyPoints.filter { Calendar.current.isDate($0.day, inSameDayAs: now) }
        let needYou = model.needsYouCount
        let doctorScanning = model.state(.doctor, hasValue: model.hasLanded(.doctor)) == .scanning
        let costs = model.preferences.showEstimatedCosts && model.state(.sessions, hasValue: !today.isEmpty) != .scanning

        return VStack(spacing: 0) {
            Button { openSection(.doctor) } label: {
                linkRow(symbol: needYou > 0 ? "exclamationmark.triangle" : SidebarSection.doctor.symbol,
                        tint: needYou > 0 ? HerdwayTheme.signal : .secondary,
                        title: SidebarSection.doctor.title,
                        value: needYou > 0 ? FindingBucket.needsYou.phrase(needYou) : doctorScanning ? HerdwayL10n.string("Checking…") : HerdwayL10n.string("Nothing needs you"),
                        detail: nil, valueTint: needYou > 0 ? HerdwayTheme.signal : .secondary)
            }
            .buttonStyle(MenuBarCardButtonStyle(tint: HerdwayTheme.accentText, radius: Metrics.controlRadius, showsSurface: false))
            Divider().padding(.leading, 32)
            Button {
                model.openSessions(on: now)
                openSection(.sessions)
            } label: {
                linkRow(symbol: "chart.bar", tint: .secondary, title: HerdwayL10n.string("Sessions started today"),
                        value: model.state(.sessions, hasValue: !today.isEmpty) == .scanning ? "—" : HerdwayL10n.format("%@ tokens", Format.tokens(today.reduce(0) { $0 + $1.tokens })),
                        detail: costs ? HerdwayL10n.format("API-rate estimate %@", DailyTokensChart.Point.costText(of: today)) : nil,
                        valueTint: .primary)
            }
            .buttonStyle(MenuBarCardButtonStyle(tint: HerdwayTheme.accentText, radius: Metrics.controlRadius, showsSurface: false))
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(HerdwayTheme.surface)
    }

    private func linkRow(symbol: String, tint: Color, title: String, value: String, detail: String?, valueTint: Color) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).font(.callout.weight(.medium)).foregroundStyle(tint)
                .frame(width: 16).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.medium)).foregroundStyle(.primary)
                if let detail { Text(detail).font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail) }
            }
            Spacer()
            Text(value).font(.callout.monospacedDigit()).foregroundStyle(valueTint)
            Image(systemName: "chevron.right").font(.caption2.weight(.medium)).foregroundStyle(.secondary).accessibilityHidden(true)
        }
        .padding(.horizontal, 8).padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Open Herdway") { openSection(.overview) }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            Spacer(minLength: 6)
            Button("Quota details", action: openQuota)
                .buttonStyle(.inlineLink).font(.callout)
            Button {
                triggerSettings()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(HerdwayTheme.surface)
    }

    private func triggerSettings() {
        if let openSettings {
            openSettings()
        } else {
            model.openSettings()
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}


/// The cached quota windows. Reads the snapshot and the shared clock, and nothing that the runtime sampler
/// touches, so a live-process sample cannot redraw it.
private struct MenuBarQuotaBlock: View {
    @EnvironmentObject private var model: AppModel
    let now: Date
    let openQuota: () -> Void
    let openSection: (SidebarSection) -> Void
    @Binding var showingCacheInfo: Bool

    var body: some View {
        let summaries = model.quota.summaries(at: now)
        let antigravity = model.inventory.agentStatus(.antigravity)
        let antigravitySummary = summaries.first(where: { $0.agent == .antigravity })
        let localReadings = summaries.filter { $0.agent != .antigravity }.flatMap(\.readings)
        let refills: [String: QuotaRefill] = Dictionary(localReadings.compactMap { r in
            model.quotaHistory.shownRefill(for: r, runway: QuotaRunway(r)).map { (r.id, $0) }
        }, uniquingKeysWith: { first, _ in first })

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Remaining quota").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { showingCacheInfo.toggle() } label: {
                    Image(systemName: "info.circle").font(.callout).foregroundStyle(.secondary).frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless).accessibilityLabel("About quota freshness")
                .popover(isPresented: $showingCacheInfo) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("How quota is updated").font(.headline)
                        Text("Percentages show remaining quota. Claude Code and Codex write local readings. Check usage asks Antigravity’s CLI for its current account limits.")
                        Text("Usable readings whose reset has not passed lead. Recent readings come before older ones, then windows marked active, then the most-used. Different model families keep their own limits.")
                        Text("After 30 minutes, or when the cache time is unknown, the title says cached and the menu ring stops showing a current balance. The last percentage stays in the cards.")
                        Text("After a reset, Herdway waits for a newer record. Rescan reads local files. Only the agent can refresh its quota cache.")
                    }.font(.callout).padding(18).frame(width: 310)
                }
                Button(action: openQuota) {
                    Image(systemName: "arrow.up.right").font(.callout.weight(.medium)).foregroundStyle(HerdwayTheme.accentText).frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless).accessibilityLabel("Open all quota details")
            }

            if let lead = localReadings.first {
                MenuBarLeadQuotaCard(reading: lead, refill: refills[lead.id], openDetails: openQuota)
                let rest = Array(localReadings.dropFirst())
                if !rest.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(rest.enumerated()), id: \.element.id) { index, reading in
                            if index > 0 {
                                Divider().padding(.horizontal, 12)
                            }
                            MenuBarSecondaryQuotaRow(reading: reading, refill: refills[reading.id], openDetails: openQuota)
                        }
                    }
                    .background(HerdwayTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(HerdwayTheme.border, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
            }

            if let antigravitySummary {
                AntigravityMenuQuotaCard(status: antigravity, summary: antigravitySummary)
            } else if let antigravity, antigravity.isInstalled {
                AntigravityMenuQuotaCard(status: antigravity, summary: nil)
            }

            if summaries.isEmpty {
                let copy = model.emptyQuotaCopy
                if antigravity?.isInstalled != true || !copy.usageAgents.isEmpty || !model.quota.expiredWindows.isEmpty {
                    emptyCard(copy)
                }
            }

            if !model.quota.expiredWindows.isEmpty {
                DisclosureGroup("\(Format.count(model.quota.expiredWindows.count, "older window")) awaiting new records") {
                    Text(model.quota.expiredWindows.joined(separator: "\n"))
                        .font(.caption2).textSelection(.enabled).padding(.top, 4)
                }.font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func emptyCard(_ copy: QuotaEmptyCopy) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(copy.title, systemImage: "gauge.with.dots.needle.33percent")
                .font(.callout.weight(.semibold))
            if let detail = copy.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(copy.usageAgents) { agent in
                if let url = agent.quotaUsageURL {
                    Link(agent.quotaUsageLinkTitle, destination: url).buttonStyle(.bordered)
                }
            }
            if let action = copy.action {
                Button(action.title) {
                    switch action {
                    case .inventory: openSection(.inventory)
                    case .agents: openSection(.agents)
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(HerdwayTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(HerdwayTheme.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}

/// What is running right now. This is the block the two-second runtime sample legitimately invalidates.
private struct MenuBarActivityBlock: View {
    @EnvironmentObject private var model: AppModel
    @State private var runtime = RuntimeSnapshot()
    let openSection: (SidebarSection) -> Void

    var body: some View {
        let live = LiveFamily.group(runtime.liveSessions)
        let now = runtime.sampledAt ?? Date()
        let waitingHeadline = LiveStateCopy.headline(waiting: model.waitingForYou)
        let scanning = model.state(.runtime, hasValue: !runtime.liveSessions.isEmpty) == .scanning
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(SidebarSection.runtime.title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { openSection(.runtime) } label: {
                    HStack(spacing: 4) {
                        Text(scanning ? HerdwayL10n.string("View sessions") : Format.count(runtime.liveSessions.count, "session"))
                        Image(systemName: "chevron.right").imageScale(.small)
                    }
                    .frame(minHeight: 22)
                }
                .buttonStyle(.inlineLink).font(.callout)
                .accessibilityLabel("Open \(SidebarSection.runtime.title)")
                .accessibilityValue(scanning ? HerdwayL10n.string("Checking") : Format.count(runtime.liveSessions.count, "session"))
            }
            if let waitingHeadline {
                Label(waitingHeadline, systemImage: "hand.raised.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.caution)
                    .lineLimit(1)
            }
            if !model.notFollowedUp.isEmpty {
                Button(Format.count(model.notFollowedUp.count, "result") + " not followed up") {
                    model.openSessions(chip: .notFollowedUp); openSection(.sessions)
                }
                .buttonStyle(.inlineLink).font(.caption)
            }
            if live.isEmpty {
                Text(scanning ? "Checking for active sessions…" : "No sessions running.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(live.prefix(2)) { family in
                let session = family.parent
                let state = session.state
                let host = session.callsForYou ? session.hostApp : nil
                VStack(alignment: .leading, spacing: 6) {
                    Button { if host == nil || !model.jump(to: session) { openSection(.runtime) } } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 7) {
                                AgentBadge(agent: session.agent).fixedSize()
                                Text(session.name).font(.callout.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                                Spacer(minLength: 4)
                                if let host {
                                    Label(LiveStateCopy.jumpTitle(host), systemImage: "arrow.up.forward.app")
                                        .font(.caption.weight(.medium)).foregroundStyle(HerdwayTheme.accentText)
                                        .lineLimit(1).layoutPriority(1)
                                } else {
                                    Image(systemName: "chevron.right").font(.caption2.weight(.medium)).foregroundStyle(.secondary).accessibilityHidden(true)
                                }
                            }
                            LiveStateLine(state: state, now: now)
                            if let tokens = session.contextTokens, let window = session.contextWindow, window > 0 {
                                HStack {
                                    Text(session.contextJustCompacted ? "Context · just compacted" : "Context used")
                                    Spacer()
                                    Text(Format.percent(Double(tokens) / Double(window))).monospacedDigit().foregroundStyle(.primary)
                                }.font(.caption2).foregroundStyle(.secondary)
                                UsageBar(value: Double(tokens) / Double(window), tint: session.agent.tint)
                            }
                        }
                        .padding(11)
                    }
                    .buttonStyle(MenuBarCardButtonStyle(tint: session.callsForYou ? .caution : session.agent.tint, radius: 10))
                    .accessibilityLabel(LiveStateCopy.spoken(session, now: now) + (host.map { ". \(LiveStateCopy.jumpTitle($0))" } ?? ". Open \(SidebarSection.runtime.title)"))
                    .help(host.map(LiveStateCopy.jumpHelp) ?? "Open \(SidebarSection.runtime.title)")
                    LiveFamilyDetails(family: family)
                    if let recap = session.shownRecap {
                        LiveRecapLine(recap: recap, font: .caption2, now: now).padding(.horizontal, 10)
                    }
                }
            }
            if live.count > 2 {
                let hidden = live.dropFirst(2).flatMap { [$0.parent] + $0.children }
                let alsoWaiting = hidden.waitingForYou.count
                let hiddenCount = Format.count(hidden.count, "more live session")
                let overflowTitle = alsoWaiting > 0
                    ? HerdwayL10n.format("View %@ · %lld waiting for you", hiddenCount, alsoWaiting)
                    : HerdwayL10n.format("View %@", hiddenCount)
                Button(overflowTitle) { openSection(.runtime) }
                    .buttonStyle(.inlineLink).font(.caption)
            }
        }
        .onAppear { runtime = model.runtime }
        .onReceive(model.runtimeUpdates) { runtime = $0 }
    }
}

/// The menu uses stationary, opaque cards. Workspace hover effects translate the tracked view, animate
/// blurred shadows, and scale/filter the entire label on press. In a repeatedly presented MenuBarExtra,
/// avoid those compositing effects and keep the hit region fixed as the pointer crosses a card's edges.
struct MenuBarCardButtonStyle: ButtonStyle {
    var tint: Color = .accentColor
    var radius: CGFloat = 10
    var showsSurface = true

    func makeBody(configuration: Configuration) -> some View {
        CardBody(configuration: configuration, tint: tint, radius: radius, showsSurface: showsSurface)
    }

    private struct CardBody: View {
        let configuration: ButtonStyle.Configuration
        let tint: Color
        let radius: CGFloat
        let showsSurface: Bool
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false

        var body: some View {
            configuration.label
                .modifier(MenuBarCardChrome(tint: tint, radius: radius, showsSurface: showsSurface,
                                            hovered: hovered && isEnabled, pressed: configuration.isPressed && isEnabled))
                .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .onHover { hovered = $0 }
                .onDisappear { hovered = false }
        }
    }
}

/// Shared by the button and the pointer-state render tests. Feedback changes only the background and
/// border; the label and its hit target never move, scale, fade, or acquire an animated shadow.
struct MenuBarCardChrome: ViewModifier {
    let tint: Color
    let radius: CGFloat
    var showsSurface = true
    var hovered = false
    var pressed = false
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                if showsSurface { shape.fill(HerdwayTheme.surface) }
                shape.fill(tint.opacity(pressed ? 0.12 : hovered ? 0.06 : 0))
            }
            .overlay {
                if showsSurface || hovered || pressed {
                    shape.strokeBorder(hovered || pressed ? tint : HerdwayTheme.border,
                                       lineWidth: contrast == .increased ? 1.5 : 1)
                        .allowsHitTesting(false)
                }
            }
    }
}
