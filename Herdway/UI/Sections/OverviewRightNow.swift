import SwiftUI

/// A reading column for sessions and a narrower column for limits and setup. Each column
/// keeps its intrinsic height, so a busy project cannot stretch an empty quota panel.
struct WorkColumns: Layout {
    private let spacing: CGFloat = 24
    private let minTwoColumnWidth: CGFloat = 760

    private func primaryWidth(_ width: CGFloat) -> CGFloat {
        width - spacing - max(310, min(395, (width * 0.35).rounded()))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 960
        if subviews.count == 2 && width >= minTwoColumnWidth {
            let w0 = primaryWidth(width)
            let w1 = width - spacing - w0
            let h0 = subviews[0].sizeThatFits(ProposedViewSize(width: w0, height: nil)).height
            let h1 = subviews[1].sizeThatFits(ProposedViewSize(width: w1, height: nil)).height
            return CGSize(width: width, height: max(h0, h1))
        }
        var totalHeight: CGFloat = 0
        for (idx, subview) in subviews.enumerated() {
            if idx > 0 { totalHeight += spacing }
            totalHeight += subview.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
        return CGSize(width: width, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        if subviews.count == 2 && bounds.width >= minTwoColumnWidth {
            let w0 = primaryWidth(bounds.width)
            let w1 = bounds.width - spacing - w0
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading,
                              proposal: ProposedViewSize(width: w0, height: nil))
            subviews[1].place(at: CGPoint(x: bounds.minX + w0 + spacing, y: bounds.minY), anchor: .topLeading,
                              proposal: ProposedViewSize(width: w1, height: nil))
            return
        }
        var y = bounds.minY
        for subview in subviews {
            let h = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: h))
            y += h + spacing
        }
    }
}

// MARK: - Runway (QuotaPier)

/// The same ranked reading as the menu bar. A stale reading never gets an active gauge.
struct RunwayCard: View {
    @EnvironmentObject private var model: AppModel
    let openAll: (() -> Void)?
    @State private var showingWhy = false

    /// The other windows in one line: "5-hour 98% · Codex Weekly 51% as of 9:14 PM".
    ///
    /// An old window says how old — unless the lead above it already said the same time, which is the usual case
    /// for windows from one agent's one snapshot.
    nonisolated static func others(_ readings: [QuotaReading], lead: QuotaReading) -> String {
        let leadAge = QuotaRunway(lead).isOld ? QuotaRunway(lead).ageClause : nil
        return readings.filter { $0.id != lead.id }.prefix(3).map { r in
            let name = r.window.agent == lead.window.agent ? r.menuWindowLabel : "\(r.window.agent.shortName) \(r.menuWindowLabel)"
            let runway = QuotaRunway(r)
            let value = r.remaining == nil ? "no reading" : r.percentLabel
            let age = runway.isOld && runway.ageClause != leadAge ? " \(runway.ageClause ?? "cached")" : ""
            return "\(name) \(value)" + age
        }.joined(separator: " · ")
    }

    var body: some View {
        let readings = model.quota.readings(at: model.quotaDisplayDate)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Text("Quota remaining").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                if let capacity = model.verdict.sentences.first(where: { $0.topic == .quota }) {
                    Button { showingWhy.toggle() } label: {
                        Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Where this window went")
                    .popover(isPresented: $showingWhy, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(FigureEmphasis.attributed(capacity.text, font: .callout)).font(.callout)
                            Text(capacity.working).font(.caption).foregroundStyle(.secondary)
                        }
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .padding(18).frame(width: 380)
                    }
                }
                Spacer(minLength: 4)
                if let openAll, !readings.isEmpty || !model.quota.expiredWindows.isEmpty {
                    Button("All windows", action: openAll)
                        .buttonStyle(.inlineLink).font(.callout)
                        .accessibilityLabel("Show every quota window")
                }
            }
            if let lead = readings.first {
                let runway = QuotaRunway(lead)
                let refill = model.quotaHistory.shownRefill(for: lead, runway: runway)
                VStack(spacing: 4) {
                    if let remaining = runway.remaining, !runway.isOld {
                        CapacityDial(remaining: remaining, label: lead.percentLabel,
                                     pace: runway.evenPace, tone: runway.tone)
                    } else if runway.remaining != nil {
                        Text(lead.percentLabel).font(.herdwayDisplay).foregroundStyle(.secondary)
                        Text(runway.ageClause ?? "At last reading").foregroundStyle(.secondary)
                    }
                    Text("\(lead.window.agent.displayName) · \(lead.menuWindowLabel)")
                        .font(.body.weight(.semibold))
                    if let reset = runway.resetClause {
                        Text(reset.prefix(1).uppercased() + reset.dropFirst())
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if let refill {
                        Label(refill.sentence, systemImage: "arrow.clockwise")
                            .font(.callout.weight(.medium)).foregroundStyle(Color.positive)
                    } else if let line = runway.paceLine {
                        Text(line).font(.callout.weight(.medium)).foregroundStyle(runway.tone.color)
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(lead.window.agent.displayName) \(lead.window.label): \(refill?.sentence ?? runway.sentence)")
                let trend = model.quotaHistory.trend(for: lead.window, at: lead.now, activity: model.localActivity)
                if let jump = trend.jump { QuotaJumpLine(jump: jump, now: lead.now) }
                if runway.isOld || runway.state == .noReading, let url = lead.window.agent.quotaUsageURL {
                    Link(destination: url) { Label(lead.window.agent.quotaUsageLinkTitle, systemImage: "arrow.up.right") }
                        .buttonStyle(.bordered).controlSize(.small).frame(maxWidth: .infinity)
                }
                if readings.count > 1 {
                    Divider()
                    ForEach(readings.dropFirst().prefix(3)) { reading in
                        let secondary = QuotaRunway(reading)
                        HStack(spacing: 8) {
                            AgentMonogram(agent: reading.window.agent, size: 21).accessibilityHidden(true)
                            Text("\(reading.window.agent.shortName) · \(reading.menuWindowLabel)")
                                .lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            if secondary.isOld, reading.remaining != nil {
                                Text(secondary.ageClause ?? "Cached").foregroundStyle(.secondary)
                            }
                            Text(reading.remaining == nil ? "No reading" : reading.percentLabel)
                                .fontWeight(.semibold).monospacedDigit()
                                .foregroundStyle(secondary.isOld ? Color.secondary : .primary)
                        }
                        .font(.callout)
                        .accessibilityElement(children: .combine)
                        .help(reading.window.agent.displayName + " · " + reading.window.label + " · " + secondary.sentence)
                    }
                }
            } else {
                let copy = model.emptyQuotaCopy
                Text(copy.title).font(.callout.weight(.semibold))
                if let detail = copy.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                ForEach(copy.usageAgents) { agent in
                    if let url = agent.quotaUsageURL {
                        Link("Open \(agent.shortName) usage", destination: url).buttonStyle(.inlineLink).font(.callout)
                    }
                }
            }
        }
        .herdwayCard(padding: 18)
    }
}

/// A half circle maps the percentage to an angle. The fine radial marker shows the
/// share that would remain at an even pace at the time of the reading.
private struct CapacityDial: View {
    let remaining: Double
    let label: String
    let pace: Double?
    let tone: QuotaRunway.Tone
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let progress = min(1, max(0, remaining / 100))
        let stroke = StrokeStyle(lineWidth: 12, lineCap: .round)
        let tint = tone == .calm || tone == .neutral ? Color.positive : tone.color
        ZStack(alignment: .bottom) {
            ZStack {
                Circle().trim(from: 0.5, to: 1)
                    .stroke(HerdwayTheme.inset, style: stroke)
                if progress > 0 {
                    Circle().trim(from: 0.5, to: 0.5 + progress / 2)
                        .stroke(tint, style: stroke)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: progress)
                }
                if let pace {
                    Capsule().fill(HerdwayTheme.inkPrimary)
                        .frame(width: 2, height: 19)
                        .offset(y: -91)
                        .rotationEffect(.degrees(1.8 * pace - 90))
                }
            }
            .frame(width: 182, height: 182)
            .frame(height: 91, alignment: .top)
            VStack(spacing: 0) {
                Text(label).font(.herdwayDisplay.monospacedDigit()).tracking(-0.8)
                Text("left").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 10)
        .help(pace.map { "Even pace would leave " + Format.percent($0 / 100) } ?? "Remaining quota")
    }
}

struct NextUpCard: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let needYou = model.needsYouCount
        let later = model.findingCounts[.whenYouHaveTime] ?? 0
        let item = model.nextUp.first
            ?? DoctorTriage.ranked(model.findings.filter { FindingReviews.bucket($0, reviews: model.reviews) == .whenYouHaveTime }).first
        let scanning = model.state(.doctor, hasValue: model.hasLanded(.doctor)) == .scanning
        let tint: Color = needYou > 0 ? HerdwayTheme.signal : item != nil ? .caution : .positive
        let title = scanning || needYou > 0 ? "Needs attention" : item != nil ? "Suggested review" : "Setup check"

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: item == nil ? "stethoscope" : "exclamationmark.triangle").foregroundStyle(tint)
                Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if let item {
                    let more = needYou > 0 ? needYou - (FindingReviews.bucket(item, reviews: model.reviews) == .needsYou ? 1 : 0)
                                           : max(0, later - 1)
                    Button { model.navigate(to: .doctor) } label: {
                        Text(more > 0 ? "\(more) more" : "Doctor")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.inlineLink)
                }
            }
            if scanning && model.findings.isEmpty {
                Label(ScanCopy.scanning(.doctor), systemImage: "stethoscope").font(.callout).foregroundStyle(.secondary)
            } else if let item {
                Text(item.title)
                    .font(.body.weight(.semibold))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Text(item.leadSentence)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                HStack(spacing: 10) {
                    FixButtons(fixes: Array(item.fixes.prefix(1)), finding: item, prominentFirst: true)
                    ReviewButton(findings: [item])
                    Spacer(minLength: 0)
                }
            } else {
                HStack(spacing: 10) {
                    HerdwayIllustration(artwork: .welcome, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Nothing needs you").font(.herdwaySectionTitle)
                        Text(Self.quietSummary(findingsCount: model.findings.count, counts: model.findingCounts))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 4)
    }

    nonisolated static func quietSummary(findingsCount: Int, counts: [FindingBucket: Int]) -> String {
        guard findingsCount > 0 else { return HerdwayL10n.string("No findings in this scan.") }
        let remaining = [FindingBucket.whenYouHaveTime, .forAwareness].compactMap { bucket -> String? in
            let count = counts[bucket] ?? 0
            return count > 0 ? bucket.phrase(count) : nil
        }
        if !remaining.isEmpty {
            return HerdwayL10n.format("%@ in Doctor.", remaining.joined(separator: " · "))
        }
        return HerdwayL10n.string("All findings reviewed in Doctor.")
    }
}

// MARK: - Live Runtime

/// What is running now. Isolated child view so the two-second runtime sampler redraws this card alone and
/// never invalidates Overview's quota instrument or charts.
struct LiveNowCard: View {
    @EnvironmentObject private var model: AppModel
    @State private var runtime = RuntimeSnapshot()

    var body: some View {
        let live = runtime.liveSessions.orderedByState
        let now = runtime.sampledAt ?? Date()
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Live sessions").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(live.count > 3 ? "View all \(live.count)" : "Live Runtime") {
                    model.navigate(to: .runtime)
                }
                .buttonStyle(.inlineLink).font(.callout)
            }
            if live.isEmpty {
                Label(model.liveSessionCount > 0 ? "\(Format.count(model.liveSessionCount, "session")) running"
                      : model.hasLanded(.runtime) ? "No sessions running" : ScanCopy.scanning(.runtime),
                      systemImage: "waveform.path.ecg")
                    .foregroundStyle(.secondary).padding(.vertical, 5)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(live.prefix(3).enumerated()), id: \.element.id) { i, session in
                        if i > 0 { Divider().padding(.leading, 46) }
                        HStack(spacing: 12) {
                            AgentMonogram(agent: session.agent, size: 34).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(session.agent.shortName).fontWeight(.semibold).fixedSize()
                                    Text(session.name).foregroundStyle(.secondary)
                                        .lineLimit(2).help(session.name)
                                }
                                LiveStateLine(state: session.state, now: now, font: .callout, lineLimit: 2)
                            }
                            Spacer(minLength: 0)
                            if let tokens = session.contextTokens, let window = session.contextWindow, window > 0 {
                                let value = Double(tokens) / Double(window)
                                VStack(alignment: .trailing, spacing: 5) {
                                    Text(Format.percent(value)).font(.caption.monospacedDigit())
                                    MeterBar(value: value, tint: session.agent.tint, height: 4)
                                }
                                .frame(width: 52)
                                .accessibilityLabel("Context used, \(Format.percent(value))")
                                .help("\(Format.percent(value)) of context used")
                            }
                            let key = session.agent.rawValue + "|" + session.sessionId
                            if let host = session.hostApp {
                                Button(session.callsForYou ? LiveStateCopy.jumpTitle(host) : "Focus") {
                                    model.jump(to: session)
                                }
                                .buttonStyle(.bordered).controlSize(.small)
                                .help(LiveStateCopy.jumpHelp(host))
                                .accessibilityLabel("\(LiveStateCopy.jumpTitle(host)), where \(session.name) is running")
                            } else if model.sessions.record(id: key) != nil {
                                Button("Inspect") { model.openSession(id: key) }
                                    .buttonStyle(.bordered).controlSize(.small)
                                    .help("Open the indexed conversation in Sessions")
                                    .accessibilityLabel("Inspect \(session.name) in Sessions")
                            }
                        }
                        .padding(.vertical, 11)
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(LiveStateCopy.spoken(session, now: now))
                    }
                }
            }
        }
        .herdwayCard(padding: 16)
        .onAppear { runtime = model.runtime }
        .onReceive(model.runtimeUpdates) { runtime = $0 }
    }
}

// MARK: - An insight

struct InsightRow: View {
    let sentence: OverviewVerdict.Sentence
    let tint: Color
    let label: String
    let open: () -> Void
    @State private var showingWorking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Label(label, systemImage: symbol)
                    .font(.body.weight(.semibold)).foregroundStyle(tint)
                Spacer(minLength: 0)
                info
            }
            Button(action: open) {
                Text(FigureEmphasis.attributed(sentence.headline, font: .callout))
                    .font(.callout).foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(NavigationRowButtonStyle())
            .help("Open \(sentence.destination.label)")
            .accessibilityLabel(sentence.headline + ". Open " + sentence.destination.label)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var symbol: String {
        switch sentence.topic {
        case .time: "timer"
        case .tokens: "square.3.layers.3d"
        case .quota: "gauge.with.dots.needle.67percent"
        case .stops: "pause.circle"
        }
    }

    private var info: some View {
            Button { showingWorking.toggle() } label: {
                Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("How this is measured")
            .help(sentence.topic.workingLabel)
            .popover(isPresented: $showingWorking, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Eyebrow(text: label, tint: tint)
                    Text(FigureEmphasis.attributed(sentence.text, font: .callout)).font(.callout).foregroundStyle(.primary)
                    Text(sentence.working).font(.caption).foregroundStyle(.secondary)
                }
                .lineSpacing(3).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(18).frame(width: 380)
            }
    }
}

// MARK: - Return to a conversation (MemoPier Handoffs)

/// Runtime updates publish often. Re-select history only when membership changes, including
/// when one agent replaces another while the total number of live sessions stays the same.
struct RecentWork: View {
    @EnvironmentObject private var model: AppModel
    @State private var live = Set<String>()

    var body: some View {
        RecentSessionsCard(sessions: RecentSessions.select(from: model.sessions.sessions, excluding: live))
            .onReceive(model.runtimeUpdates) { snapshot in
                let ids = Set(snapshot.liveSessions.map { $0.agent.rawValue + "|" + $0.sessionId })
                if live != ids { live = ids }
            }
    }
}

/// A short, actionable history instead of more dashboard totals. Opening a row inspects it in Herdway; the
/// separate copy/resume/continue controls use the existing validated actions.
struct RecentSessionsCard: View {
    @EnvironmentObject private var model: AppModel
    let sessions: [SessionRecord]

    var body: some View {
        if !model.notFollowedUp.isEmpty { NotFollowedUpCard() }
        else if !sessions.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Recent sessions").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    Button("All sessions") { model.openSessions(chip: nil) }
                        .buttonStyle(.inlineLink).font(.callout)
                        .accessibilityLabel("All sessions")
                }
                if let latest = sessions.first {
                    FeaturedRecentSession(session: latest)
                    if sessions.count > 1 { remainingSessions }
                }
            }
        }
    }

    private var remainingSessions: some View {
        VStack(spacing: 0) {
            ForEach(Array(sessions.dropFirst().enumerated()), id: \.element.id) { index, session in
                if index > 0 { Divider().padding(.horizontal, 12) }
                RecentSessionRow(session: session, compact: true)
            }
        }
        .padding(4)
        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
    }
}

struct RecentSessionRow: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord
    var isLatest = false
    var compact = false

    var body: some View {
        HStack(spacing: 12) {
            Button { model.openSession(id: session.id) } label: {
                HStack(spacing: 12) {
                    AgentMonogram(agent: session.agent, size: isLatest ? 34 : 28)
                        .frame(width: 34)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(RecentSessions.title(session))
                            .font(isLatest ? .herdwaySectionTitle : .callout.weight(.medium)).foregroundStyle(.primary)
                            .lineLimit(1).truncationMode(.tail)
                        HStack(spacing: 6) {
                            Text(session.projectLabel)
                                .lineLimit(1).truncationMode(.middle)
                            Text("·").accessibilityHidden(true)
                            Text(session.agent.shortName).fixedSize()
                            if let date = RecentSessions.activityDate(session) {
                                Text("·").accessibilityHidden(true)
                                Text(Format.relative(date)).font(.herdwayMono).fixedSize()
                            }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                }
                .padding(10).contentShape(RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
            }
            .buttonStyle(CardButtonStyle(radius: Metrics.tileRadius))
            .help("\(RecentSessions.title(session))\n\(session.projectLabel)\nOpen session details")
            .accessibilityLabel("Open \(RecentSessions.title(session)), \(session.agent.displayName), \(session.projectLabel)")
            if compact {
                Menu("Session actions", systemImage: "ellipsis") {
                    Button("Open session details") { model.openSession(id: session.id) }
                    SessionResumeMenuItems(session: session)
                }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton)
                .fixedSize().padding(.trailing, 8)
            } else {
                SessionResumeButton(session: session, namesSession: true).padding(.trailing, 12)
            }
        }
        .background(isLatest ? HerdwayTheme.accent.opacity(0.04) : .clear,
                    in: RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
        .contextMenu {
            Button("Open session details") { model.openSession(id: session.id) }
            SessionResumeMenuItems(session: session)
        }
        .task(id: session) { if compact { await model.resumeLocations.check(session) } }
    }
}
