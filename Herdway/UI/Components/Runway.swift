import SwiftUI

extension QuotaRunway.Tone {
    var color: Color {
        switch self {
        case .neutral: .secondary
        case .calm: HerdwayTheme.accentText
        case .caution: .caution
        case .critical: .critical
        }
    }
}

/// What is left of a window as a calibrated precision bar, with a crisp vertical vernier tick where an even pace
/// would leave it.
///
/// The menu-bar card's and hero runway card's primary gauge: one instant comparison — is the fill short of the
/// even-pace vernier or past it. An old reading is drawn faded and without a tick, because its fill is not where
/// the window is now.
struct RunwayBar: View {
    let runway: QuotaRunway
    var tint: Color
    var height: CGFloat = 6
    /// Draws subtle Braun vernier ruler tick hairlines along the track on primary studio instrument cards.
    var calibrated: Bool = false
    /// Anchors an `even pace` datum caption under the vernier mark when space allows (hero Overview card).
    var showEvenPaceLabel: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            GeometryReader { geo in
                let width = geo.size.width
                let left = min(1, max(0, (runway.remaining ?? 0) / 100))
                let fillWidth = left > 0 ? max(height, width * left) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(HerdwayTheme.inset)
                        .overlay {
                            Capsule().strokeBorder(HerdwayTheme.border.opacity(contrast == .increased ? 0.9 : 0.65),
                                                   lineWidth: contrast == .increased ? 1 : 0.5)
                        }
                    if calibrated && width > 60 {
                        Canvas { context, size in
                            let majorCount = 10
                            let minorPerMajor = 4
                            let totalSteps = majorCount * minorPerMajor
                            for step in 1..<totalSteps {
                                let x = size.width * CGFloat(step) / CGFloat(totalSteps)
                                let isMajor = step.isMultiple(of: minorPerMajor)
                                let tickH: CGFloat = isMajor ? size.height : size.height * 0.55
                                let y0 = (size.height - tickH) / 2
                                var path = Path()
                                path.move(to: CGPoint(x: x, y: y0))
                                path.addLine(to: CGPoint(x: x, y: y0 + tickH))
                                context.stroke(path,
                                               with: .color(HerdwayTheme.border.opacity(isMajor ? 0.75 : 0.42)),
                                               lineWidth: isMajor ? 0.85 : 0.5)
                            }
                        }
                        .clipShape(Capsule())
                    }
                    // A new reading moves the fill smoothly rather than jumping it — after a reset, the bar refills.
                    Capsule().fill(tint.opacity(runway.isOld ? 0.35 : 0.92))
                        .frame(width: fillWidth)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.45), value: left)
                    if !runway.isOld, let even = runway.evenPace {
                        // The vernier tick stands proud of the bar so it reads as an instrument mark, not a gap.
                        let x = min(max(0, width - 2), max(0, width * even / 100 - 1))
                        RoundedRectangle(cornerRadius: 1)
                            .fill(HerdwayTheme.inkPrimary.opacity(0.88))
                            .frame(width: 2, height: height + 6)
                            .offset(x: x)
                    }
                }
                .frame(height: height)
                .frame(maxHeight: .infinity)
            }
            .frame(height: height + 6)

            if showEvenPaceLabel, !runway.isOld, let even = runway.evenPace {
                GeometryReader { geo in
                    let width = geo.size.width
                    let labelWidth: CGFloat = 58
                    let rawX = width * even / 100 - labelWidth / 2
                    let clampedX = min(max(0, width - labelWidth), max(0, rawX))
                    Text("even pace")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .frame(width: labelWidth, alignment: .center)
                        .offset(x: clampedX)
                }
                .frame(height: 11)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A window's readings from its start to its reset, against the line an even pace would draw.
///
/// The Overview card's replacement for the sparkline and the ring. The y axis is what is left, so the line and
/// the dotted even-pace diagonal share a direction — down towards the reset — and a line under the diagonal is
/// a window being used faster than it can sustain. There is no projection: the chart stops at the last reading,
/// and what the account spends next is the person's decision, not Herdway's forecast.
struct RunwayChart: View {
    let trend: QuotaTrend
    let reading: QuotaReading
    let runway: QuotaRunway
    let tint: Color
    var height: CGFloat = 72

    /// The span drawn: the window's own start and reset where the vendor published both, else the samples'.
    private var domain: ClosedRange<Date>? {
        if let start = reading.window.windowStart, let reset = reading.window.resetsAt, start < reset {
            let first = trend.segments.first?.first?.at ?? start
            return min(start, first)...reset
        }
        return trend.domain
    }

    /// The runs split into lines and single readings, by the sparkline's rule: a run narrower than 1 % of the
    /// domain cannot be told from a dot, so it is drawn as the reading it is. Pure, so it can be asserted.
    nonisolated static func marks(segments: [[QuotaSample]], domain: ClosedRange<Date>) -> (lines: [[QuotaSample]], dots: [QuotaSample]) {
        let width = domain.upperBound.timeIntervalSince(domain.lowerBound)
        guard width > 0 else { return ([], segments.compactMap(\.last)) }
        var lines: [[QuotaSample]] = [], dots: [QuotaSample] = []
        for run in segments {
            guard let first = run.first, let last = run.last else { continue }
            if run.count >= 2, last.at.timeIntervalSince(first.at) / width >= 0.01 { lines.append(run) }
            else { dots.append(last) }
        }
        return (lines, dots)
    }

    var body: some View {
        if let domain {
            let split = Self.marks(segments: trend.segments, domain: domain)
            let faded = runway.isOld ? 0.45 : 1.0
            VStack(alignment: .leading, spacing: 3) {
                // This has no axes, hover or selectable marks. A Canvas draws the same samples with one
                // view instead of retaining a Charts/AttributeGraph node for every area and line mark.
                Canvas { context, size in
                    let width = domain.upperBound.timeIntervalSince(domain.lowerBound)
                    guard width > 0, size.width > 0, size.height > 0 else { return }
                    func point(_ at: Date, _ left: Double) -> CGPoint {
                        CGPoint(x: at.timeIntervalSince(domain.lowerBound) / width * size.width,
                                y: (1 - min(100, max(0, left)) / 100) * size.height)
                    }
                    func dot(_ at: Date, _ left: Double, area: Double) {
                        let center = point(at, left)
                        let radius = sqrt(area / .pi)
                        context.fill(Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                                           width: 2 * radius, height: 2 * radius)),
                                     with: .color(tint.opacity(faded)))
                    }
                    // Studio horizontal calibration hairlines (25%, 50%, 75%) behind the curve.
                    for fraction in [0.25, 0.50, 0.75] {
                        let y = size.height * fraction
                        var grid = Path()
                        grid.move(to: CGPoint(x: 0, y: y))
                        grid.addLine(to: CGPoint(x: size.width, y: y))
                        context.stroke(grid, with: .color(HerdwayTheme.border.opacity(0.45)), lineWidth: 0.6)
                    }
                    if let start = reading.window.windowStart, let reset = reading.window.resetsAt, start < reset {
                        var even = Path()
                        even.move(to: point(start, 100))
                        even.addLine(to: point(reset, 0))
                        context.stroke(even, with: .color(HerdwayTheme.inkTertiary.opacity(0.55)),
                                       style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    }
                    for samples in split.lines {
                        guard let first = samples.first, let last = samples.last else { continue }
                        var line = Path()
                        line.move(to: point(first.at, 100 - first.usedPercent))
                        for sample in samples.dropFirst() { line.addLine(to: point(sample.at, 100 - sample.usedPercent)) }
                        var area = line
                        area.addLine(to: point(last.at, 0))
                        area.addLine(to: point(first.at, 0))
                        area.closeSubpath()
                        context.fill(area, with: .linearGradient(Gradient(colors: [tint.opacity(0.22 * faded), tint.opacity(0.01)]),
                                                               startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                        context.stroke(line, with: .color(tint.opacity(faded)),
                                       style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    }
                    for sample in split.dots {
                        dot(sample.at, 100 - sample.usedPercent, area: 10)
                    }
                    // A rise this Mac's agent did not make (T76): a dashed connector between the two readings —
                    // something happened in there, Herdway does not draw what — and a ring on the later one.
                    if let jump = trend.jump, domain.contains(jump.from.at), domain.contains(jump.to.at) {
                        let from = point(jump.from.at, 100 - jump.from.usedPercent)
                        let to = point(jump.to.at, 100 - jump.to.usedPercent)
                        var connector = Path()
                        connector.move(to: from)
                        connector.addLine(to: to)
                        context.stroke(connector, with: .color(HerdwayTheme.inkSecondary.opacity(0.65 * faded)),
                                       style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [3, 3]))
                        context.stroke(Path(ellipseIn: CGRect(x: to.x - 4, y: to.y - 4, width: 8, height: 8)),
                                       with: .color(HerdwayTheme.inkPrimary.opacity(0.75 * faded)), lineWidth: 1.3)
                    }
                    if let remaining = runway.remaining, let at = reading.window.fetchedAt, domain.contains(at) {
                        dot(at, remaining, area: 34)
                    }
                    if domain.contains(reading.now) {
                        let x = point(reading.now, 0).x
                        var rule = Path()
                        rule.move(to: CGPoint(x: x, y: 0))
                        rule.addLine(to: CGPoint(x: x, y: size.height))
                        context.stroke(rule, with: .color(HerdwayTheme.inkTertiary.opacity(0.45)), lineWidth: 1)
                        context.draw(Text("now").font(.system(size: 9.5, weight: .medium, design: .monospaced)).foregroundColor(HerdwayTheme.inkSecondary),
                                     at: CGPoint(x: min(size.width - 24, x + 3), y: 0), anchor: .topLeading)
                    }
                }
                .frame(height: height)
                HStack {
                    Text(reading.window.windowStart == nil ? "first reading" : "start")
                    Spacer()
                    Text(runway.resetClause ?? "")
                }
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.spokenSummary(runway: runway, jump: trend.jump, now: reading.now))
        }
    }

    /// What VoiceOver reads for the chart: the runway sentence, the reference line, and the marked jump.
    nonisolated static func spokenSummary(runway: QuotaRunway, jump: QuotaJump?, now: Date) -> String {
        var text = runway.sentence
        if runway.evenPace != nil { text += ". The dotted line is where an even pace would leave you." }
        if let jump { text += (text.hasSuffix(".") ? " " : ". ") + "Marked: " + jump.spokenLine(now: now) }
        return text
    }
}

/// The card's "not from this Mac" line (T76): the rise and the span this Mac's agent was idle, with an ⓘ that
/// gives the two readings and every place the use could have come from — none of them chosen.
struct QuotaJumpLine: View {
    let jump: QuotaJump
    let now: Date
    @State private var showing = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "arrow.up.right").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(jump.line(now: now)).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(jump.spokenLine(now: now))
            Button { showing.toggle() } label: {
                Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Where else use can come from")
            .help("What Herdway checked, and where else use can come from")
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                Text(jump.explanation(now: now))
                    .font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(18).frame(width: 360)
            }
        }
    }
}

/// The ⓘ beside a window: the numbers behind the sentence, stated once, where the window is explained.
struct RunwayInfo: View {
    let reading: QuotaReading
    let runway: QuotaRunway
    let trend: QuotaTrend
    /// Set while the card carries the other agent's line under "Limit reached" (HANDOFF_PLAN T100): what that line is.
    var roomNote: ScreenNote? = nil
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("About this window's pace and reading")
        .help("How this reading is measured")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text("\(reading.window.agent.displayName) · \(reading.window.label)").font(.headline)
                // The reading's own label, rounded down as the card, the menu and the ring round it: to the
                // nearest, 0.4 % used read 99 % on the card and "100% left" here.
                if let even = runway.evenPace, runway.remaining != nil {
                    Text("\(reading.percentLabel) left at the reading; an even pace would have left \(Format.percent(even / 100)) then. Even pace assumes use spread evenly across the whole window, nights included — a reference, not advice.")
                }
                if let pace = trend.pace {
                    Text(pace + " This is arithmetic over the hours sampled, not a forecast.")
                }
                Text(reading.cacheLabel + " from " + reading.window.source + ". " + ScreenNote.quotaTokenProxy.text)
                    .foregroundStyle(.secondary)
                if trend.isDrawable { Text(trend.caption).foregroundStyle(.secondary) }
                if let roomNote { Text(roomNote.text).foregroundStyle(.secondary) }
            }
            .font(.callout).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(18).frame(width: 360)
        }
    }
}
